import AppKit
import Foundation
import Testing
@testable import Flayer

/// The signal that lets the still give way to the film: one per open, and for a film that goes on where it was left, not before mpv
/// has reached that position.
@Suite("The first picture of a film", .serialized)
@MainActor struct PlaybackFirstFrameTests {
    private static let ffmpeg = "/opt/homebrew/bin/ffmpeg"
    private nonisolated static var hasNative: Bool {
        FileManager.default.isExecutableFile(atPath: ffmpeg) && MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }
    }

    private func make() throws -> (PlaybackCoordinator, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-first-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))), folder)
    }

    @Test func aPictureFileIsThereAtOnceAndTheSignalBelongsToThatOpen() async throws {
        let (c, folder) = try make()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("picture.png")
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(rep.representation(using: .png, properties: [:])).write(to: file)
        #expect(!c.firstFramePresented)
        try await c.open(.init(source: .url(file)))
        #expect(c.firstFramePresented && c.model.media?.isStillImage == true)
        c.close()
        #expect(!c.firstFramePresented, "another generation")
        await c.shutdown(); c.library.close()
    }

    @Test(.enabled(if: hasNative)) func aFilmThatGoesOnIsAnnouncedAtItsPosition() async throws {
        let (c, folder) = try make()
        defer { try? FileManager.default.removeItem(at: folder) }
        let clip = folder.appendingPathComponent("clip.mkv")
        let made = try await BackendProcess.run(executable: URL(fileURLWithPath: Self.ffmpeg),
                                                arguments: ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=30", "-c:v", "libx264", "-g", "250", clip.path])
        try #require(made.status == 0)
        try await c.open(.init(source: .url(clip), autoplay: false, startTime: 20, enginePreference: .mpv))
        for _ in 0..<400 where !c.firstFramePresented { try await Task.sleep(for: .milliseconds(10)) }
        #expect(c.firstFramePresented)
        let position = await c.mpv?.playbackSnapshot().position ?? 0
        #expect(position >= 19, "the picture from the beginning does not count: \(position)")
        await c.shutdown(); c.library.close()
    }
}
