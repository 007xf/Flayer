import AppKit
import Foundation
import Observation
import Testing
@testable import Flayer

/// attachAISubtitle, unloadAISubtitles and deleteAISubtitleResult against a real libmpv playing a generated file.
@Suite("AI subtitle attach and delete on the player", .serialized)
@MainActor struct PlaybackAISubtitleSelectionTests {
    @Test(.timeLimit(.minutes(2)))
    func attachingOverAnEmbeddedPrimaryKeepsTheSecondaryAndDeletingRestoresThePrimary() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-ai-subtitle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let embedded = folder.appendingPathComponent("embedded.srt"), secondary = folder.appendingPathComponent("secondary.srt")
        try Data("1\n00:00:01,000 --> 00:00:03,000\nEmbedded\n".utf8).write(to: embedded)
        try Data("1\n00:00:01,000 --> 00:00:03,000\nSecond\n".utf8).write(to: secondary)
        let movie = folder.appendingPathComponent("movie.mkv"), ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let made = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-nostdin",
            "-f", "lavfi", "-i", "testsrc2=s=160x120:r=10:d=6", "-i", embedded.path, "-map", "0:v", "-map", "1:s",
            "-c:v", "libx264", "-preset", "ultrafast", "-c:s", "srt", movie.path], timeout: 15)
        #expect(made.status == 0)

        let scratch = TranscriptionScratchFiles()
        try scratch.prepare()
        let result = scratch.folder.appendingPathComponent("01 recognition.srt")
        try Data("1\n00:00:02,000 --> 00:00:04,000\nRecognized\n".utf8).write(to: result)
        let identity = try #require(TranscriptIdentity.direct(URL(string: "https://video.invalid/movie.mp4")!, size: 42))
        try AIResultSidecar.write(.transcript(language: "ja", engine: .whisper, modelName: "fixture", identity: identity,
                                              now: Date(timeIntervalSince1970: 42)), nextTo: result)

        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        do {
            try await c.open(.init(source: .files([movie]), autoplay: false, enginePreference: .mpv))
            let core = try #require(c.mpv)
            c.retainTranscriptionFiles(scratch)
            let embeddedID = try #require(c.model.tracks.first { $0.id.kind == .subtitle }?.id)
            try await core.loadSubtitle(url: secondary, secondary: true)
            let secondaryID = try await selectedSecondary(core)
            #expect(secondaryID != Int(embeddedID.raw))
            #expect(try await core.propertyString("sid") == embeddedID.raw)

            // Attach: the recognition becomes the primary track, the secondary stays, and the old primary is remembered.
            #expect(try await c.loadTranscriptionSubtitle(result, for: c.generation))
            let attached = try #require(try await core.propertyString("sid").flatMap(Int.init))
            #expect(attached != Int(embeddedID.raw) && attached != secondaryID)
            #expect(try await selectedSecondary(core) == secondaryID)
            let attachedID = FlayerTrackID(kind: .subtitle, raw: String(attached))
            await settle(c.model) { c.model.selectedTracks[.subtitle] == attachedID && c.aiSubtitleResult(for: attachedID) != nil }
            #expect(c.model.secondarySubtitle?.raw == String(secondaryID))
            #expect(c.previousPrimarySubtitle(forAIResult: attachedID) == embeddedID)

            // Delete: the embedded track is primary again, the secondary is untouched, and the file is gone.
            try await c.deleteAISubtitleResult(attachedID)
            #expect(try await core.propertyString("sid") == embeddedID.raw)
            #expect(try await selectedSecondary(core) == secondaryID)
            let remaining = try await core.currentTrackList().filter { $0.kind == "sub" }.map(\.id)
            #expect(!remaining.contains(attached) && remaining.contains(Int(embeddedID.raw)!) && remaining.contains(secondaryID))
            #expect(!FileManager.default.fileExists(atPath: result.path))
            #expect(!FileManager.default.fileExists(atPath: AIResultSidecar.url(for: result).path))
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
    }

    private func selectedSecondary(_ core: MPVBackend) async throws -> Int {
        try #require(try await core.propertyString("secondary-sid").flatMap(Int.init))
    }

    /// Returns once the predicate holds, woken by the observable player model and never by a timer.
    private func settle(_ model: FlayerPlayerModel, until predicate: () -> Bool) async {
        while !predicate() {
            await withCheckedContinuation { continuation in
                withObservationTracking {
                    _ = model.tracks; _ = model.selectedTracks; _ = model.secondarySubtitle
                } onChange: { continuation.resume() }
            }
        }
    }
}
