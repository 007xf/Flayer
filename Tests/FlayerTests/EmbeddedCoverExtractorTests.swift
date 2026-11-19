import Foundation
import Testing
@testable import Flayer

/// Media with covers is generated with ffmpeg from pictures drawn in code. Without ffmpeg these tests are skipped.
@Suite("Embedded cover extraction", .serialized)
struct EmbeddedCoverExtractorTests {
    private let tools = EmbeddedCoverTools.locate()

    private func coverJPEG(in folder: URL, name: String = "cover-source.jpg", width: Int = 400, height: Int = 600, seed: Int = 3) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try ArtworkTestSupport.jpeg(width: width, height: height, seed: seed).write(to: url)
        return url
    }

    private func make(_ file: URL, cover: URL?, how: String, name: String = "cover.jpg", mime: String = "image/jpeg") async throws {
        let ffmpeg = try #require(ArtworkTestSupport.ffmpeg)
        var arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=10:duration=2"]
        switch how {
        case "mp4-picture":
            arguments += ["-i", cover!.path, "-map", "0", "-map", "1", "-c:v:0", "libx264", "-pix_fmt", "yuv420p", "-c:v:1", "copy", "-disposition:v:1", "attached_pic"]
        case "mkv-attachment":
            arguments += ["-c:v", "mpeg4", "-attach", cover!.path, "-metadata:s:t", "mimetype=\(mime)", "-metadata:s:t", "filename=\(name)"]
        default:
            arguments += ["-c:v", "mpeg4"]
        }
        arguments.append(file.path)
        let result = try await BackendProcess.run(executable: ffmpeg, arguments: arguments, timeout: 60)
        #expect(result.status == 0, "ffmpeg: \(String(decoding: result.stderr, as: UTF8.self))")
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func mp4CoverAtomIsExtractedAndNormalised() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("cover")
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("Film (2014).mp4")
        try await make(video, cover: try coverJPEG(in: folder), how: "mp4-picture")
        let cover = try #require(await EmbeddedCoverExtractor.extract(from: video, tools: tools))
        #expect(cover.origin == .attachedPicture && Array(cover.data.prefix(3)) == [0xFF, 0xD8, 0xFF])
        let normalized = try #require(await EmbeddedCoverExtractor.normalizedCover(from: video, tools: tools))
        #expect(normalized.width == 400 && normalized.height == 600)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func matroskaImageAttachmentNamedCoverIsExtracted() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("cover")
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("clip.mkv")
        try await make(video, cover: try coverJPEG(in: folder, width: 800, height: 1200), how: "mkv-attachment")
        let normalized = try #require(await EmbeddedCoverExtractor.normalizedCover(from: video, tools: tools))
        #expect(normalized.width == 600 && normalized.height == 900, "scaled to the box: \(normalized.width)x\(normalized.height)")
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func matroskaOpaqueAttachmentNamedCoverIsDumpedFromTheHeader() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("cover")
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("clip.mkv")
        try await make(video, cover: try coverJPEG(in: folder), how: "mkv-attachment", mime: "application/octet-stream")
        let work = folder.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let cover = try #require(await EmbeddedCoverExtractor.extract(from: video, tools: tools, workFolder: work))
        #expect(cover.origin == .attachment)
        #expect(try ArtworkImageNormalizer.normalize(cover.data).width == 400)
        // Nothing is left behind in the work folder by this call.
        #expect(try FileManager.default.contentsOfDirectory(atPath: work.path).isEmpty)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func attachmentsThatAreNotCoversAreIgnored() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("cover")
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("clip.mkv")
        try await make(video, cover: try coverJPEG(in: folder), how: "mkv-attachment", name: "font.ttf", mime: "application/octet-stream")
        #expect(await EmbeddedCoverExtractor.extract(from: video, tools: tools) == nil)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func filesWithoutCoverAndNonMediaGiveNothing() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("cover")
        defer { try? FileManager.default.removeItem(at: folder) }
        let plain = folder.appendingPathComponent("plain.mkv")
        try await make(plain, cover: nil, how: "plain")
        #expect(await EmbeddedCoverExtractor.extract(from: plain, tools: tools) == nil)
        let text = folder.appendingPathComponent("notes.mp4")
        try "not a movie".write(to: text, atomically: true, encoding: .utf8)
        #expect(await EmbeddedCoverExtractor.extract(from: text, tools: tools) == nil)
        #expect(await EmbeddedCoverExtractor.extract(from: folder, tools: tools) == nil, "a directory")
        #expect(await EmbeddedCoverExtractor.extract(from: folder.appendingPathComponent("missing.mkv"), tools: tools) == nil)
        #expect(await EmbeddedCoverExtractor.extract(from: URL(string: "https://example.invalid/a.mp4")!, tools: tools) == nil)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func absentToolsMeanNoCoverNotAnError() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("cover")
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("Film.mp4")
        try await make(video, cover: try coverJPEG(in: folder), how: "mp4-picture")
        #expect(await EmbeddedCoverExtractor.extract(from: video, tools: EmbeddedCoverTools(ffprobe: nil, ffmpeg: nil)) == nil)
        #expect(await EmbeddedCoverExtractor.extract(from: video, tools: EmbeddedCoverTools(ffprobe: tools.ffprobe, ffmpeg: nil)) == nil)
        let bogus = folder.appendingPathComponent("no-such-tool")
        #expect(await EmbeddedCoverExtractor.extract(from: video, tools: EmbeddedCoverTools(ffprobe: bogus, ffmpeg: bogus)) == nil)
        #expect(await EmbeddedCoverExtractor.normalizedCover(from: video, tools: EmbeddedCoverTools(ffprobe: nil, ffmpeg: nil)) == nil)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func theSizeCapAppliesToBothKinds() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("cover")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cover = try coverJPEG(in: folder)
        let size = try Data(contentsOf: cover).count
        let picture = folder.appendingPathComponent("a.mp4")
        try await make(picture, cover: cover, how: "mp4-picture")
        let attachment = folder.appendingPathComponent("b.mkv")
        try await make(attachment, cover: cover, how: "mkv-attachment", mime: "application/octet-stream")
        #expect(await EmbeddedCoverExtractor.extract(from: picture, tools: tools, maximumBytes: size - 1) == nil)
        #expect(await EmbeddedCoverExtractor.extract(from: attachment, tools: tools, maximumBytes: size - 1) == nil)
        #expect(await EmbeddedCoverExtractor.extract(from: picture, tools: tools, maximumBytes: size + 4096) != nil)
        #expect(await EmbeddedCoverExtractor.extract(from: attachment, tools: tools, maximumBytes: size + 4096) != nil)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func aCoverThatIsNotAnImageIsRefusedByValidation() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("cover")
        defer { try? FileManager.default.removeItem(at: folder) }
        let junk = folder.appendingPathComponent("junk.jpg")
        try Data("<svg xmlns='http://www.w3.org/2000/svg'><script>1</script></svg>".utf8).write(to: junk)
        let video = folder.appendingPathComponent("evil.mkv")
        try await make(video, cover: junk, how: "mkv-attachment", mime: "application/octet-stream")
        // The bytes come out (the extractor does not judge pictures) ...
        let raw = await EmbeddedCoverExtractor.extract(from: video, tools: tools)
        #expect(raw != nil)
        // ... and the validated path refuses them.
        #expect(await EmbeddedCoverExtractor.normalizedCover(from: video, tools: tools) == nil)
    }

    @Test func aToolThatHangsIsStoppedAtTheTimeout() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("cover")
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("slow-ffprobe")
        try "#!/bin/sh\nsleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let media = folder.appendingPathComponent("x.mp4")
        try Data(repeating: 0, count: 64).write(to: media)
        let started = Date()
        let result = await EmbeddedCoverExtractor.extract(from: media, tools: EmbeddedCoverTools(ffprobe: script, ffmpeg: script), timeout: 0.6)
        #expect(result == nil)
        #expect(Date().timeIntervalSince(started) < 6, "stopped by the time limit, not after 30 s")
    }
}
