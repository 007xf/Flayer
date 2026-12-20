import Foundation
import Testing
@testable import Flayer

@MainActor @Suite struct ClassicDownloadedSubtitleTests {
    private let good = Data("1\n00:00:00,000 --> 00:00:02,000\nfirst subtitle\n".utf8)
    private let empty = Data("WEBVTT\n\n".utf8)
    private func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    @Test func badResponseDoesNotEraseCachedOrActiveTrack() throws {
        let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("chosen.srt"), c = SubtitleController()
        #expect(try c.installClassicDownload(good, to: file) == .loaded)
        let before = c.documentRevision
        let html = Data("<html>service temporarily unavailable</html>".utf8)
        #expect(throws: SubtitleError.self) { try c.installClassicDownload(html, to: file) }
        #expect(try Data(contentsOf: file) == good)
        #expect(c.documentRevision == before && c.externalURL == file && c.cues.first?.text == "first subtitle")
        let new = dir.appendingPathComponent("absent/other.srt")
        #expect(throws: SubtitleError.self) { try c.installClassicDownload(html, to: new) }
        #expect(!FileManager.default.fileExists(atPath: new.deletingLastPathComponent().path))
    }

    @Test func headerOnlyKnownFormatIsNotAnErrorButCannotClobberAnything() throws {
        let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("empty.vtt"), c = SubtitleController()
        #expect(try c.installClassicDownload(empty, to: file) == .empty)
        #expect(try Data(contentsOf: file) == empty)
        #expect(c.document?.format == .webVTT && c.cues.isEmpty)
        let real = dir.appendingPathComponent("good.srt")
        #expect(try c.installClassicDownload(good, to: real) == .loaded)
        let revision = c.documentRevision, unused = dir.appendingPathComponent("new.vtt")
        #expect(try c.installClassicDownload(empty, to: unused) == .keptExisting)
        #expect(c.documentRevision == revision && c.externalURL == real)
        #expect(!FileManager.default.fileExists(atPath: unused.path))
        c.unload()
        try good.write(to: file)
        #expect(try c.installClassicDownload(empty, to: file) == .keptExisting)
        #expect(try Data(contentsOf: file) == good && c.document == nil)
    }

    @Test func writeFailureLeavesOriginalTrackAndRevisionIntact() throws {
        let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = SubtitleController(), file = dir.appendingPathComponent("original.srt")
        _ = try c.installClassicDownload(good, to: file)
        let revision = c.documentRevision
        do {
            _ = try c.installClassicDownload(good, to: file.appendingPathComponent("cannot-write.srt"))
            Issue.record("a regular file cannot be a parent directory")
        } catch { }
        #expect(c.documentRevision == revision && c.externalURL == file)
        #expect(try Data(contentsOf: file) == good)
    }
}
