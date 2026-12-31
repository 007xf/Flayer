import AppKit
import AVFoundation
import Foundation
import Observation
import Testing
@testable import Flayer

/// Every size the coordinator publishes, in order. Entries are written a turn later than the change, so wait for the last one;
/// `missed` tells whether the coordinator counted more changes than there are entries.
@MainActor @Observable private final class SizeLog {
    private(set) var sizes: [CGSize?] = []
    /// What the coordinator still said while the first change was made: the setter calls this before the new value is there.
    @ObservationIgnored private(set) var atFirstChange: (width: Int?, phase: FlayerPhase)?
    /// Runs once, right after the first change is written down.
    @ObservationIgnored var afterFirstChange: (() -> Void)?
    @ObservationIgnored private let start: UInt64
    @ObservationIgnored private let coordinator: PlaybackCoordinator
    init(_ c: PlaybackCoordinator) { coordinator = c; start = c.firstFrame.geometryRevision; sizes = [c.displaySize]; watch() }
    var missed: Int { Int(coordinator.firstFrame.geometryRevision - start) - (sizes.count - 1) }
    private func watch() {
        let c = coordinator
        withObservationTracking { _ = c.displaySize } onChange: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.atFirstChange == nil { self.atFirstChange = (c.model.media?.width, c.model.phase) }
            }
            Task { @MainActor in
                guard let self else { return }
                self.sizes.append(c.displaySize)
                self.watch()
                if let hook = self.afterFirstChange { self.afterFirstChange = nil; hook() }
            }
        }
    }
}

/// The size the picture is shown at. Real films made with ffmpeg, real libmpv with OpenGL and the system engine, no window.
@Suite("Size the picture is shown at", .serialized, .timeLimit(.minutes(3)))
@MainActor struct PlaybackCoordinatorDisplaySizeTests {
    private enum Colour: String { case red, green, blue, yellow, other }
    private static let native = ["width", "height", "dwidth", "dheight", "video-params", "video-out-params", "video-dec-params",
                                 "video-rotate", "video-aspect-override", "video-crop", "vid"]

    private func withCoordinator(_ run: (PlaybackCoordinator, URL) async throws -> Void) async throws {
        _ = NSApplication.shared
        let folder = try ArtworkTestSupport.scratchFolder("display-size")
        defer { try? FileManager.default.removeItem(at: folder) }
        var configuration = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: false, audioEnabled: false,
                                                             hardwareDecoding: false, persistHistory: false)
        configuration.similarFiles = .selected
        let c = PlaybackCoordinator(configuration: configuration,
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json"), persistHistory: false),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        do { try await run(c, folder) } catch { await c.shutdown(); c.library.close(); throw error }
        await c.shutdown(); c.library.close()
    }

    private func ffmpeg(_ arguments: [String], to file: URL) async throws -> URL {
        let tool = try #require(ArtworkTestSupport.ffmpeg)
        let result = try await BackendProcess.run(executable: tool, arguments: ["-hide_banner", "-loglevel", "error", "-nostdin", "-y"] + arguments + [file.path], timeout: 60)
        try #require(result.status == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        return file
    }

    /// Four bright quarters: red and green above, blue and yellow below.
    private func film(_ name: String, in folder: URL, _ width: Int = 320, _ height: Int = 240, sar: String? = nil, extra: [String] = []) async throws -> URL {
        let w = width / 2, h = height / 2
        var picture = "color=c=red:s=\(width)x\(height):r=25:d=2,drawbox=x=\(w):y=0:w=\(w):h=\(h):c=lime:t=fill"
            + ",drawbox=x=0:y=\(h):w=\(w):h=\(h):c=blue:t=fill,drawbox=x=\(w):y=\(h):w=\(w):h=\(h):c=yellow:t=fill"
        if let sar { picture += ",setsar=" + sar }
        return try await ffmpeg(["-f", "lavfi", "-i", picture, "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"] + extra,
                                to: folder.appendingPathComponent(name))
    }

    /// A phone clip: the pixels of `film`, with a display matrix of a quarter-turn counter-clockwise.
    private func rotatedFilm(_ name: String, in folder: URL) async throws -> URL {
        let plain = try await film("plain-" + name, in: folder)
        let file = try await ffmpeg(["-display_rotation", "90", "-i", plain.path, "-c", "copy"], to: folder.appendingPathComponent(name))
        #expect(try await probe(file, "stream_side_data=rotation").contains("90"))
        return file
    }

    private func probe(_ file: URL, _ entries: String) async throws -> String {
        let tool = try #require(ArtworkTestSupport.ffprobe)
        let result = try await BackendProcess.run(executable: tool, arguments: ["-v", "error", "-select_streams", "v", "-show_entries", entries, "-of", "csv=p=0", file.path], timeout: 60)
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func open(_ c: PlaybackCoordinator, _ url: URL, _ engine: FlayerEngineKind = .mpv) async throws {
        try await c.open(.init(source: .url(url), autoplay: false, enginePreference: engine))
    }

    /// Waits for a change of what `value` observes; the limit only ends a test that has failed.
    private func reach(_ value: @escaping @MainActor () -> Bool) async -> Bool {
        let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let limit = Task { try? await Task.sleep(for: .seconds(10)); changes.continuation.finish() }
        defer { limit.cancel() }
        var next = changes.stream.makeAsyncIterator()
        while true {
            if withObservationTracking(value, onChange: { changes.continuation.yield() }) { return true }
            if await next.next() == nil { return value() }
        }
    }

    private func expectSize(_ c: PlaybackCoordinator, _ width: Double, _ height: Double, _ what: Comment, sourceLocation: SourceLocation = #_sourceLocation) async {
        let wanted = CGSize(width: width, height: height)
        if await reach({ c.displaySize == wanted }) { return }
        let facts = (try? await c.mpv?.propertySnapshot(Self.native))?.strings.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
        Issue.record("\(what): wanted \(wanted), published \(String(describing: c.displaySize)); mpv: \(facts ?? "none")", sourceLocation: sourceLocation)
    }

    /// Waits for the last entry of the log; no change may be missing in it.
    private func expectEnd(of log: SizeLog, _ last: CGSize?, sourceLocation: SourceLocation = #_sourceLocation) async {
        #expect(await reach { log.sizes.last == .some(last) }, "the last entry: \(log.sizes)", sourceLocation: sourceLocation)
        #expect(log.missed == 0, "changes that are not in the log: \(log.sizes)", sourceLocation: sourceLocation)
    }

    private func expectDecoded(_ c: PlaybackCoordinator, _ width: Int = 320, _ height: Int = 240, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(c.model.media?.width == width && c.model.media?.height == height, "the decoded size stays", sourceLocation: sourceLocation)
    }

    /// The picture read back: its size, and the colour close to each corner (above left, above right, below left, below right).
    private func expectPicture(_ c: PlaybackCoordinator, longestSide: Int, _ width: Int, _ height: Int, _ corners: [Colour],
                               sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try #require(await reach { c.firstFramePresented }, sourceLocation: sourceLocation)
        // A quarter-turn makes mpv decode the paused picture again: read once that has ended.
        if let core = c.mpv {
            let native = await core.playbackSnapshot().generation
            _ = await core.waitForPicture(generation: native)
        }
        let image = try #require(await c.pictureOnScreenAsync(longestSide: longestSide), sourceLocation: sourceLocation)
        #expect(image.width == width && image.height == height, "read \(image.width) x \(image.height)", sourceLocation: sourceLocation)
        let data = try #require(image.dataProvider?.data as Data?, sourceLocation: sourceLocation)
        func colour(_ x: Int, _ y: Int) -> Colour {
            let at = y * image.bytesPerRow + x * 4
            switch (data[at] > 140, data[at + 1] > 140, data[at + 2] > 140) {
            case (true, false, false): return .red
            case (false, true, false): return .green
            case (false, false, true): return .blue
            case (true, true, false): return .yellow
            default: return .other
            }
        }
        let right = image.width - 3, below = image.height - 3
        let found = [colour(2, 2), colour(right, 2), colour(2, below), colour(right, below)]
        #expect(found == corners, "no bars, and the right way up", sourceLocation: sourceLocation)
    }

    // Automatic rotation is decided by the file, not by its encoded grid or by the last displayed frame.
    @Test(arguments: [false, true], [
        ("mp4", 0), ("mp4", 90), ("mp4", 180), ("mp4", 270),
        ("mkv", 0), ("mkv", 90), ("mkv", 180), ("mkv", 270)
    ])
    func automaticRotationUsesTheFilesMark(uprightPixels: Bool, markedFile: (String, Int)) async throws {
        try await withCoordinator { c, folder in
            let (container, fileMark) = markedFile
            let w = uprightPixels ? 240 : 320, h = uprightPixels ? 320 : 240
            let plain = try await film("时轨之门.mp4", in: folder, w, h)
            let file = try await ffmpeg(["-display_rotation", String(fileMark), "-i", plain.path, "-c", "copy"],
                                        to: folder.appendingPathComponent("星环战记.\(container)"))
            try await open(c, file)
            let swaps = fileMark % 180 == 90
            let fileW = Double(swaps ? h : w), fileH = Double(swaps ? w : h), portrait = fileH > fileW
            await expectSize(c, fileW, fileH, "unadjusted film")
            expectDecoded(c, w, h)
            let core = try #require(c.mpv)
            let (decoded, native, track) = try await orientationInputs(core)
            let mpvMark = Double((360 - fileMark) % 360) // mpv reports clockwise rotation.
            try #require((track["demux-rotation"].double ?? 0) == mpvMark)
            try #require(native["rotate"].double == mpvMark)
            try #require(decoded["rotate"].double == (container == "mkv" ? 0 : mpvMark),
                         "fixture must exercise the MKV container-only mark vs the MP4 frame mark")
            try #require(decoded["dw"].double == Double(w) && decoded["dh"].double == Double(h))
            try #require(await reach { c.sourceIsPortrait != nil })
            #expect(c.sourceIsPortrait == portrait)
            // Both cases now *look* portrait; only the portrait source needs an extra 90°.
            let previous = portrait ? 0 : 90
            if !portrait {
                var hand = c.currentVideoAdjustments; hand.rotationDegrees = previous; c.setVideoAdjustments(hand)
                await expectSize(c, fileH, fileW, "turned by hand")
            }
            let runtime = try #require(c.commandRuntime), service = try #require(runtime.videoService)
            let quarter = FlayerCommandID(rawValue: "flayer.menu.101_0_11_11_5")
            try #require(runtime.state(of: quarter)?.isEnabled == true)
            #expect(runtime.perform(quarter))
            let first = c.currentVideoAdjustments.rotationDegrees
            try service.applyAutoRotate()
            #expect(c.currentVideoAdjustments.rotationDegrees == first, "a second call in the same turn")
            await expectSize(c, max(fileW, fileH), min(fileW, fileH), "automatic quarter turn reached mpv")
            let wanted = portrait ? 90 : 0
            #expect(c.currentVideoAdjustments.rotationDegrees == wanted)
            #expect(try await core.propertyDouble("video-rotate") == Double(wanted))
            try service.applyAutoRotate()
            #expect(c.currentVideoAdjustments.rotationDegrees == wanted, "now that the output reflects Flayer's angle")
            #expect(runtime.perform(quarter))
            #expect(c.currentVideoAdjustments.rotationDegrees == previous, "switching off restores the earlier angle")
            await expectSize(c, min(fileW, fileH), max(fileW, fileH), "restored angle reached mpv")
        }
    }

    @Test(arguments: [false, true])
    func autoRotationUsesFilePixelsRatherThanCropOrAspect(crop: Bool) async throws {
        try await withCoordinator { c, folder in
            let file = try await film("晴空物语.mp4", in: folder, 240, 320, sar: "2/1")
            try await open(c, file)
            await expectSize(c, 480, 320, "wide pixels turn upright storage into a landscape film")
            expectDecoded(c, 240, 320)
            if crop {
                var geometry = AdvancedVideoGeometry()
                geometry.crop = .init(x: 40, y: 40, width: 80, height: 240)
                try await c.advancedMedia.applyGeometry(geometry)
            } else {
                var adjusted = c.currentVideoAdjustments; adjusted.aspectRatio = 0.5; c.setVideoAdjustments(adjusted)
            }
            try #require(await reach { (c.displaySize?.height ?? 0) > (c.displaySize?.width ?? 0) })
            let runtime = try #require(c.commandRuntime)
            let threeQuarter = FlayerCommandID(rawValue: "flayer.menu.101_0_11_11_6")
            try #require(runtime.state(of: threeQuarter)?.isEnabled == true)
            #expect(runtime.perform(threeQuarter))
            #expect(c.currentVideoAdjustments.rotationDegrees == 180, "natural display is landscape, output and encoded grid are portrait")
        }
    }

    /// Owner's measured container-only aspect fixture: the decoder still reports square pixels.
    @Test(arguments: ["mp4", "mkv"])
    func autoRotationUsesContainerAspectBeforeDecoderAspect(container: String) async throws {
        try await withCoordinator { c, folder in
            let plain = try await film("时轨之门.mp4", in: folder, 64, 36)
            let file = try await ffmpeg(["-i", plain.path, "-c", "copy", "-aspect", "1:2"],
                                        to: folder.appendingPathComponent("晴空物语.\(container)"))
            try await open(c, file)
            await expectSize(c, 64, 128, "the container, not the decoded pixel aspect")
            expectDecoded(c, 64, 36)
            let core = try #require(c.mpv)
            let (decoded, native, track) = try await orientationInputs(core)
            // Refuse a hollow fixture if a later ffmpeg/mpv moves the aspect into decoder parameters.
            try #require(decoded["dw"].double == 64 && decoded["dh"].double == 36)
            try #require(decoded["par"].double == 1)
            try #require(track["demux-par"].double == 0.28125)
            try #require(native["dw"].double == 64 && native["dh"].double == 128)
            try #require(await reach { c.sourceIsPortrait != nil })
            #expect(c.sourceIsPortrait == true, "the old decoder-only answer was landscape")
            let runtime = try #require(c.commandRuntime), service = try #require(runtime.videoService)
            let quarter = FlayerCommandID(rawValue: "flayer.menu.101_0_11_11_5")
            try #require(runtime.state(of: quarter)?.isEnabled == true)
            #expect(runtime.perform(quarter))
            #expect(c.currentVideoAdjustments.rotationDegrees == 90)
            await expectSize(c, 128, 64, "container portrait turned to landscape")
            #expect(try await core.propertyDouble("video-rotate") == 90)
            try service.applyAutoRotate()
            #expect(c.currentVideoAdjustments.rotationDegrees == 90)
            #expect(runtime.perform(quarter))
            await expectSize(c, 64, 128, "unadjusted container aspect restored")
        }
    }

    @Test func autoRotationUsesSelectedVideoTrackAndDoesNotGuessWhenItIsOff() async throws {
        try await withCoordinator { c, folder in
            let plain = try await film("时轨之门.mp4", in: folder, 64, 36)
            let file = try await ffmpeg(["-i", plain.path, "-display_rotation", "90", "-i", plain.path,
                                         "-map", "0:v:0", "-map", "1:v:0", "-c", "copy",
                                         "-disposition:v:0", "0", "-disposition:v:1", "default"],
                                        to: folder.appendingPathComponent("星环战记.mkv"))
            try await open(c, file)
            let core = try #require(c.mpv)
            let initial = try await core.propertySnapshot(["track-list"])
            let videos = try #require(initial.values["track-list"]).items.filter { $0["type"].text == "video" }
            try #require(videos.count == 2)
            try #require((videos[0]["demux-rotation"].double ?? 0) == 0)
            try #require(videos[1]["demux-rotation"].double == 270)
            let second = try #require(videos[1]["id"].double)
            if videos[1]["selected"].bool != true { try await core.selectTrack(kind: "video", id: Int(second)) }
            await expectSize(c, 36, 64, "the second video track has the mark")
            let (decoded, native, selected) = try await orientationInputs(core)
            try #require(decoded["rotate"].double == 0 && native["rotate"].double == 270)
            try #require(selected["id"].double == second)
            #expect(await reach { c.sourceIsPortrait == true }, "the first track's geometry must not be used")
            let runtime = try #require(c.commandRuntime)
            let quarter = FlayerCommandID(rawValue: "flayer.menu.101_0_11_11_5")
            try #require(runtime.state(of: quarter)?.isEnabled == true)
            #expect(runtime.perform(quarter))
            #expect(c.currentVideoAdjustments.rotationDegrees == 90)
            await expectSize(c, 64, 36, "selected portrait track turned by the menu")
            #expect(runtime.perform(quarter)) // off; selection must not leave the earlier angle applied.
            await expectSize(c, 36, 64, "selected track restored")
            try await core.selectTrack(kind: "video", id: nil)
            #expect(await reach { c.displaySize == nil && c.sourceIsPortrait == nil })
            #expect(await core.playbackSnapshot().sourceIsPortrait == nil)
        }
    }

    private func orientationInputs(_ core: MPVBackend) async throws -> (MPVPropertyValue, MPVPropertyValue, MPVPropertyValue) {
        let properties = try await core.propertySnapshot(["video-dec-params", "video-params", "track-list"])
        let decoded = try #require(properties.values["video-dec-params"])
        let native = try #require(properties.values["video-params"])
        let selected = try #require(properties.values["track-list"]?.items.first(where: {
            $0["type"].text == "video" && $0["selected"].bool == true
        }))
        return (decoded, native, selected)
    }

    @Test func lateSourceOrientationRunsOnceAndYieldsToManualRotationUntilReopen() async throws {
        try await withCoordinator { c, folder in
            let file = try await rotatedFilm("雾港的回声.mp4", in: folder)
            try await open(c, file)
            await expectSize(c, 240, 320, "initial file mark")
            let core = try #require(c.mpv), runtime = try #require(c.commandRuntime)
            let service = try #require(runtime.videoService)
            let present = await core.playbackSnapshot()
            try #require(present.sourceIsPortrait == true)
            // Withhold only decoder orientation; every other field is a real snapshot of this very open.
            var absent = present; absent.sourceIsPortrait = nil
            let quarter = FlayerCommandID(rawValue: "flayer.menu.101_0_11_11_5")
            try #require(runtime.state(of: quarter)?.isEnabled == true)
            c.applyMPV(absent)
            #expect(runtime.perform(quarter))
            #expect(c.currentVideoAdjustments.rotationDegrees == 0, "do not guess from width/height or output")
            c.applyMPV(present)
            #expect(c.currentVideoAdjustments.rotationDegrees == 90, "the deferred request completes without another menu action")
            var changed = present; changed.sourceIsPortrait = false
            c.applyMPV(changed)
            #expect(c.currentVideoAdjustments.rotationDegrees == 90, "a later track reconfiguration does not turn this film twice")
            #expect(runtime.perform(quarter)) // off
            c.applyMPV(absent)
            #expect(runtime.perform(quarter)) // on while unknown again
            var hand = c.currentVideoAdjustments
            hand.rotationDegrees = 270; c.setVideoAdjustments(hand)
            hand.rotationDegrees = 0; c.setVideoAdjustments(hand) // Back at the old number, still a manual choice.
            c.applyMPV(present)
            try service.applyAutoRotate()
            #expect(c.currentVideoAdjustments.rotationDegrees == 0, "late metadata and repeated calls keep the manual decision")
            try await open(c, file) // same path, new open; the cancellation belongs only to the old open
            await expectSize(c, 320, 240, "file mark plus the new open's automatic rotation")
            #expect(c.currentVideoAdjustments.rotationDegrees == 90)
            #expect(try await core.propertyDouble("video-rotate") == 90)
            c.applyMPV(changed) // from the previous native load
            #expect(c.sourceIsPortrait == true, "a stale snapshot cannot change this open's source fact")
        }
    }

    @Test func systemSettingsRetainTheirSourceBasedRotation() async throws {
        try await withCoordinator { c, folder in
            let file = try await film("星环战记.mp4", in: folder, 240, 320, sar: "2/1")
            try await open(c, file, .avfoundation)
            await expectSize(c, 480, 320, "system source canvas includes pixel aspect")
            let runtime = try #require(c.commandRuntime), service = try #require(runtime.videoService)
            #expect(runtime.state(of: FlayerCommandID(rawValue: "flayer.menu.101_0_11_11_6"))?.isEnabled == false)
            // The native menu is mpv-only. The existing Settings picker calls the same service on either engine.
            var hand = c.currentVideoAdjustments; hand.rotationDegrees = 90; c.setVideoAdjustments(hand)
            service.update { $0.autoRotate = .threeQuarter }
            try service.applyAutoRotate()
            #expect(c.currentVideoAdjustments.rotationDegrees == 180, "landscape in the unmodified system canvas")
            hand.rotationDegrees = 270; c.setVideoAdjustments(hand)
            try service.applyAutoRotate()
            #expect(c.currentVideoAdjustments.rotationDegrees == 270, "repeated Settings application must not overwrite a manual turn")
        }
    }

    // B01
    @Test func rotatedMovieKeepsDecodedSizeAndPublishesPortraitSize() async throws {
        try await withCoordinator { c, folder in
            #expect(c.displaySize == nil)
            try await open(c, try await rotatedFilm("时轨之门.mp4", in: folder))
            await expectSize(c, 240, 320, "a quarter-turn in the file")
            expectDecoded(c)
            try await expectPicture(c, longestSide: 120, 90, 120, [.green, .yellow, .red, .blue])
        }
    }

    // B02
    @Test func anamorphicMovieUsesDisplayPixels() async throws {
        try await withCoordinator { c, folder in
            let movie = try await film("星环战记.mp4", in: folder, sar: "3/2")
            #expect(try await probe(movie, "stream=sample_aspect_ratio") == "3:2")
            try await open(c, movie)
            await expectSize(c, 480, 240, "wide pixels")
            expectDecoded(c)
            try await expectPicture(c, longestSide: 120, 120, 60, [.red, .green, .blue, .yellow])
        }
    }

    // B03
    @Test func rotationAspectAndCropRepublishWhilePaused() async throws {
        try await withCoordinator { c, folder in
            try await open(c, try await film("晴空物语.mp4", in: folder))
            await expectSize(c, 320, 240, "as it is")
            var adjustments = FlayerVideoAdjustments()
            adjustments.rotationDegrees = 90; c.setVideoAdjustments(adjustments)
            await expectSize(c, 240, 320, "turned")
            adjustments.rotationDegrees = 180; c.setVideoAdjustments(adjustments)
            await expectSize(c, 320, 240, "upside down")
            adjustments.rotationDegrees = 270; c.setVideoAdjustments(adjustments)
            await expectSize(c, 240, 320, "turned the other way")
            adjustments.rotationDegrees = 0; c.setVideoAdjustments(adjustments)
            await expectSize(c, 320, 240, "turned back")
            adjustments.aspectRatio = 2; c.setVideoAdjustments(adjustments)
            await expectSize(c, 480, 240, "aspect 2:1")
            adjustments.aspectRatio = nil; c.setVideoAdjustments(adjustments)
            await expectSize(c, 320, 240, "aspect of the file")
            var geometry = AdvancedVideoGeometry()
            geometry.crop = .init(x: 40, y: 60, width: 240, height: 120)
            try await c.advancedMedia.applyGeometry(geometry)
            await expectSize(c, 240, 120, "cropped")
            try await c.advancedMedia.applyGeometry(.init())
            await expectSize(c, 320, 240, "the whole picture")
            expectDecoded(c)
            #expect(c.model.phase == .paused)
        }
    }

    // B04
    @Test func combinedGeometryIsAppliedOnce() async throws {
        try await withCoordinator { c, folder in
            try await open(c, try await film("雾港的回声.mp4", in: folder, sar: "3/2"))
            await expectSize(c, 480, 240, "wide pixels")
            var adjustments = FlayerVideoAdjustments()
            adjustments.rotationDegrees = 90; c.setVideoAdjustments(adjustments)
            await expectSize(c, 240, 480, "wide pixels, turned")
            try await expectPicture(c, longestSide: 120, 60, 120, [.blue, .red, .yellow, .green])
            var geometry = AdvancedVideoGeometry()
            geometry.crop = .init(x: 40, y: 60, width: 160, height: 120)
            try await c.advancedMedia.applyGeometry(geometry)
            await expectSize(c, 120, 240, "wide pixels, turned, cropped")
            adjustments.rotationDegrees = 0; c.setVideoAdjustments(adjustments)
            await expectSize(c, 240, 120, "wide pixels, cropped")
            // All four quarters reach into the crop.
            try await expectPicture(c, longestSide: 120, 120, 60, [.red, .green, .blue, .yellow])
            try await c.advancedMedia.applyGeometry(.init())
            await expectSize(c, 480, 240, "wide pixels again")
            expectDecoded(c)
        }
    }

    // B05
    @Test func streamReconfigurationPublishesANewSizeWithoutReopening() async throws {
        try await withCoordinator { c, folder in
            let raw = ["-g", "1", "-bsf:v", "dump_extra", "-f", "h264"]
            var bytes = try Data(contentsOf: try await film("one.h264", in: folder, extra: raw))
            bytes.append(try Data(contentsOf: try await film("two.h264", in: folder, 240, 180, sar: "3/2", extra: raw)))
            let movie = folder.appendingPathComponent("时轨之门.h264")
            try bytes.write(to: movie)
            try await open(c, movie)
            await expectSize(c, 320, 240, "the first part")
            let opened = c.generation, native = await c.mpv?.playbackSnapshot().generation
            let log = SizeLog(c)
            c.play()
            await expectSize(c, 360, 180, "the second part")
            expectDecoded(c, 240, 180)
            await expectEnd(of: log, CGSize(width: 360, height: 180))
            #expect(log.sizes.allSatisfy { $0 != nil }, "one picture follows the other: \(log.sizes)")
            #expect(c.generation == opened)
            #expect(await c.mpv?.playbackSnapshot().generation == native)
        }
    }

    // B06
    @Test func systemItemUsesPresentationSizeAndDropsOldObservations() async throws {
        try await withCoordinator { c, folder in
            let wide = try await film("星环战记.mp4", in: folder, sar: "3/2"), turned = try await rotatedFilm("晴空物语.mp4", in: folder)
            try await open(c, wide, .avfoundation)
            await expectSize(c, 480, 240, "wide pixels on the system engine")
            let old = try #require(c.avEngine.player.currentItem)
            #expect(old.presentationSize == c.displaySize)
            expectDecodedBySystem(c)
            // What the first item still has to say is queued when the second film opens, and it speaks again later.
            func speak() { old.willChangeValue(for: \.presentationSize); old.didChangeValue(for: \.presentationSize) }
            var beforeTheItem: CGSize?? = .none
            c.willStartAVFoundation = { beforeTheItem = .some(c.displaySize) }
            speak()
            try await open(c, turned, .avfoundation)
            #expect(beforeTheItem == .some(nil), "no size of the film before: \(String(describing: beforeTheItem))")
            await expectSize(c, 240, 320, "a quarter-turn on the system engine")
            let current = try #require(c.avEngine.player.currentItem)
            #expect(current !== old && current.presentationSize == c.displaySize)
            speak()
            await Task { @MainActor in }.value
            #expect(c.displaySize == CGSize(width: 240, height: 320))
            // The same open can get another item (a separate sound file does that).
            #expect(c.avEngine.replaceExternalAudioItem(AVPlayerItem(url: wide), replacing: current))
            await expectSize(c, 480, 240, "another item in the same open")
            let log = SizeLog(c)
            c.close()
            #expect(c.displaySize == nil)
            await expectEnd(of: log, nil)
        }
    }

    private func expectDecodedBySystem(_ c: PlaybackCoordinator) {
        #expect((c.model.media?.width ?? 0) > 0 && c.model.media?.engine == .avfoundation)
    }

    // B07
    @Test func sizeIsClearedAtEveryPictureBoundary() async throws {
        try await withCoordinator { c, folder in
            let movie = try await film("时轨之门.mp4", in: folder), small = try await film("small.mp4", in: folder, 240, 180)
            let sound = try await ffmpeg(["-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-t", "1"], to: folder.appendingPathComponent("sound.wav"))
            let picture = folder.appendingPathComponent("picture.png"), broken = folder.appendingPathComponent("broken.mp4")
            try ArtworkTestSupport.png(width: 64, height: 48).write(to: picture)
            try Data("not a film".utf8).write(to: broken)
            func openFilm() async throws { try await open(c, movie); await expectSize(c, 320, 240, "the film") }

            #expect(c.displaySize == nil, "nothing open")
            try await openFilm()
            let log = SizeLog(c)
            try await open(c, small)
            await expectSize(c, 240, 180, "the next film")
            await expectEnd(of: log, CGSize(width: 240, height: 180))
            #expect(log.sizes == [CGSize(width: 320, height: 240), nil, CGSize(width: 240, height: 180)], "none in between: \(log.sizes)")

            try await openFilm()
            try await open(c, sound)
            #expect(c.model.media?.isAudioOnly == true && c.displaySize == nil, "sound only")

            try await openFilm()
            try await open(c, picture)
            let drawn = try #require(NSImage(contentsOf: picture)?.size)
            #expect(c.displaySize == drawn && c.model.media?.isStillImage == true, "a picture file is a picture")
            c.close()
            #expect(c.displaySize == nil, "closed")

            try await openFilm()
            await #expect(throws: (any Error).self) { try await open(c, broken) }
            #expect(c.displaySize == nil, "a film that cannot be opened")

            var cancelled: (before: CGSize?, after: CGSize?)?
            c.willCommitOpen = { let before = c.displaySize; c.cancelOpen(); cancelled = (before, c.displaySize) }
            await #expect(throws: (any Error).self) { try await open(c, movie) }
            c.willCommitOpen = nil
            #expect(cancelled?.before == CGSize(width: 320, height: 240) && cancelled?.after == .some(nil), "cancelled: \(String(describing: cancelled))")

            try await openFilm()
            try await c.mpv?.selectTrack(kind: "video", id: nil)
            #expect(await reach { c.displaySize == nil }, "the video track is off")
            try await c.mpv?.selectTrack(kind: "video", id: 1)
            await expectSize(c, 320, 240, "the video track is on again")
            await c.shutdown()
            #expect(c.displaySize == nil, "shut down")
        }
    }

    // B07, a stream replaced within one open
    @Test(arguments: [LiveRoomInfo.Status.replay, .live])
    func sizeIsClearedWhileAnotherStreamReplacesThisOne(_ status: LiveRoomInfo.Status) async throws {
        try await withCoordinator { c, folder in
            let large = try await film("large.mp4", in: folder), small = try await film("small.mp4", in: folder, 240, 180)
            let host = "size.fixture.invalid"
            let adapter = QualityFixtureAdapter(host: host, status: status) {
                [LiveStreamCandidate(id: "large", variantID: "large", label: "720p", url: large, transport: .http, container: "mp4", lineID: "local", height: 720),
                 LiveStreamCandidate(id: "small", variantID: "small", label: "360p", url: small, transport: .http, container: "mp4", lineID: "local", height: 360)]
            }
            c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]), session: c.liveHTTPSession, capabilities: .init())
            c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
            try await open(c, try #require(URL(string: "https://\(host)/watch/1")))
            let first = try #require(await reach { c.displaySize != nil } ? c.displaySize : nil)
            let opened = c.generation
            let word = try #require(await c.mpv?.playbackSnapshot())
            #expect(word.displaySize == first && word.chapterIndex == nil)
            let log = SizeLog(c)
            // The last word of the stream before can still arrive while mpv loads the other one.
            var late: (heard: Bool, size: CGSize?)?
            log.afterFirstChange = {
                // The word has no chapter: once it is heard, this one is gone.
                c.model.currentChapterIndex = 7
                c.applyMPV(word); late = (c.model.currentChapterIndex == nil, c.displaySize)
            }
            let other = first.width == 320 ? "small" : "large"
            if status == .live { try await c.selectLiveVariant(other) } else {
                var during: CGSize?? = .none
                c.webQualityWillRestore = { c.applyMPV(word); during = .some(c.displaySize) }
                defer { c.webQualityWillRestore = nil }
                try await c.selectWebQuality(other == "small" ? "360p" : "720p")
                #expect(during == .some(nil), "the stream before is gone: \(String(describing: during))")
            }
            let next = other == "small" ? CGSize(width: 240, height: 180) : CGSize(width: 320, height: 240)
            await expectSize(c, next.width, next.height, "the other stream")
            await expectEnd(of: log, next)
            #expect(log.sizes == [first, nil, next], "none in between: \(log.sizes)")
            // Gone before mpv leaves the stream before: nothing of the other one is known yet.
            let then = try #require(log.atFirstChange)
            #expect(then.width == Int(first.width) && then.phase != .loading, "too late: \(then)")
            let answer = try #require(late)
            #expect(answer.heard && answer.size == nil, "a late word of the stream before: \(answer)")
            #expect(c.generation == opened)
        }
    }

    // B07, mpv refuses the other stream before it leaves this one
    @Test(arguments: [LiveRoomInfo.Status.replay, .live])
    func sizeComesBackWhenTheOtherStreamIsRefused(_ status: LiveRoomInfo.Status) async throws {
        try await withCoordinator { c, folder in
            let large = try await film("large.mp4", in: folder), small = try await film("small.mp4", in: folder, 240, 180)
            let host = "size.fixture.invalid"
            let adapter = QualityFixtureAdapter(host: host, status: status) {
                [LiveStreamCandidate(id: "large", variantID: "large", label: "720p", url: large, transport: .http, container: "mp4", lineID: "local", height: 720),
                 LiveStreamCandidate(id: "small", variantID: "small", label: "360p", url: small, headers: ["Not a name": "x"], transport: .http,
                                     container: "mp4", lineID: "local", height: 360)]
            }
            c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]), session: c.liveHTTPSession, capabilities: .init())
            c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
            try await open(c, try #require(URL(string: "https://\(host)/watch/1")))
            await expectSize(c, 320, 240, "the first stream")
            let native = await c.mpv?.playbackSnapshot().generation
            await #expect(throws: (any Error).self) {
                if status == .live { try await c.selectLiveVariant("small") } else { try await c.selectWebQuality("360p") }
            }
            if status == .live { #expect(await c.mpv?.playbackSnapshot().generation == native, "mpv stays on the first stream") }
            await expectSize(c, 320, 240, "the first stream again")
            try await expectPicture(c, longestSide: 80, 80, 60, [.red, .green, .blue, .yellow])
        }
    }

    // B08
    @Test func readbackIsDiscardedWhenGeometryChanges() async throws {
        try await withCoordinator { c, folder in
            try await open(c, try await film("星环战记.mp4", in: folder))
            await expectSize(c, 320, 240, "as it is")
            try await expectPicture(c, longestSide: 80, 80, 60, [.red, .green, .blue, .yellow])
            let entered = AsyncStream<Bool>.makeStream(), release = DispatchSemaphore(value: 0)
            let read = Task {
                defer { entered.continuation.finish() }
                return await c.pictureOnScreenAsync(longestSide: 80) { renderer, width, height in
                    let frame = try renderer.readFrame(width: width, height: height), isMain = Thread.isMainThread
                    entered.continuation.yield(isMain)
                    if !isMain { release.wait() }
                    return frame
                }
            }
            var events = entered.stream.makeAsyncIterator()
            #expect(await events.next() == false)
            var adjustments = FlayerVideoAdjustments()
            adjustments.aspectRatio = 2; c.setVideoAdjustments(adjustments)
            await expectSize(c, 480, 240, "aspect 2:1")
            release.signal()
            #expect(await read.value == nil, "a picture in the shape before")
            try await expectPicture(c, longestSide: 120, 120, 60, [.red, .green, .blue, .yellow])
        }
    }
}
