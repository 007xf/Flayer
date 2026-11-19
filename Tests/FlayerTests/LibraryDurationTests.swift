import Foundation
import Testing
@testable import Flayer

/// Containers AVFoundation cannot open (Matroska first of all) must still get a duration in the library,
/// and a duration that is known must never be replaced by 0.
@Suite("Library duration", .serialized)
struct LibraryDurationTests {
    @MainActor @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg))
    func probeKnowsTheDurationOfAMatroskaFile() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("duration")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try await ArtworkTestSupport.makeVideo(at: folder.appendingPathComponent("clip.mkv"), seconds: 3)
        let metadata = try await MediaProbe.metadata(for: MediaSource(url: file), network: NetworkSettings())
        #expect(metadata.duration > 2.5 && metadata.duration < 3.5, "duration seen by the probe: \(metadata.duration)")
    }

    @MainActor @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg))
    func scanStoresTheDurationOfAMatroskaFile() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("duration")
        defer { try? FileManager.default.removeItem(at: folder) }
        let media = folder.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let file = try await ArtworkTestSupport.makeVideo(at: media.appendingPathComponent("clip.mkv"), seconds: 3)
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let added = try #require(library.addFolder(media))
        await library.scanFolder(added)
        let item = try #require(library.item(for: file))
        #expect(item.duration > 2.5 && item.duration < 3.5, "duration stored for the mkv: \(item.duration)")
    }

    @MainActor @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg))
    func openingAMatroskaFileStoresItsDuration() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("duration")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try await ArtworkTestSupport.makeVideo(at: folder.appendingPathComponent("opened.mkv"), seconds: 3)
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        library.noteOpened(source: MediaSource(url: file))
        for _ in 0..<100 where (library.item(for: file)?.duration ?? 0) == 0 { try await Task.sleep(nanoseconds: 50_000_000) }
        let duration = try #require(library.item(for: file)).duration
        #expect(duration > 2.5 && duration < 3.5, "duration stored after opening: \(duration)")
    }

    @MainActor @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg))
    func aKnownDurationIsNeverOverwrittenWithZero() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("duration")
        defer { try? FileManager.default.removeItem(at: folder) }
        let media = folder.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let file = try await ArtworkTestSupport.makeVideo(at: media.appendingPathComponent("clip.mp4"), seconds: 3, codec: "libx264")
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let added = try #require(library.addFolder(media))
        await library.scanFolder(added)
        let known = try #require(library.item(for: file)).duration
        #expect(known > 2.5)
        // The file now holds bytes no tool can read (a half-written download); the rescan must keep the duration.
        try Data(repeating: 0x41, count: 4096).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: file.path)
        await library.scanFolder(added)
        #expect(try #require(library.item(for: file)).duration == known)
    }
}
