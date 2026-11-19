import Foundation
import Testing
@testable import Flayer

/// Fonts that a styled subtitle names but the system does not have: the ones
/// a fansub release ships in a folder beside the files, and MKV attachments.
@Suite("Subtitle fonts beside the file and inside the container", .serialized)
struct SubtitleFontTests {
    /// One glyph (U+E000, a solid 1000-unit block) in a family no system has.
    static let fixtureFont = Data(base64Encoded: "AAEAAAAKAIAAAwAgT1MvMiTgNIoAAAEoAAAAYGNtYXAADOBTAAABkAAAADRnbHlmA24F4AAAAcwAAAAaaGVhZDEid4oAAACsAAAANmhoZWEHCgMjAAAA5AAAACRobXR4BdwAAAAAAYgAAAAIbG9jYQANAAAAAAHEAAAABm1heHAABAAGAAABCAAAACBuYW1lmg28XwAAAegAAACHcG9zdG11aM0AAAJwAAAALAABAAAAAQAAyaknSl8PPPUAAwPoAAAAAOcRmikAAAAA5xGaKQAA/zgD6AMgAAAAAwACAAAAAAAAAAEAAAMg/zgAAAPoAAAAAAPoAAEAAAAAAAAAAAAAAAAAAAACAAEAAAACAAQAAQAAAAAAAgAAAAAAAAAAAAAAAAAAAAAAAwLuAZAABQAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAPz8/PwAA4ADgAAMg/zgAAAMgAMgAAAAAAAAAAAAAAAAAAAAgAAAB9AAAA+gAAAAAAAIAAAADAAAAFAADAAEAAAAUAAQAIAAAAAQABAABAADgAP//AADgAP//IAEAAQAAAAAAAAAAAA0AAAABAAD/OAPoAyAAAwAAFREhEQPoyAPo/BgAAAAAAAAEADYAAQAAAAAAAQAUAAAAAQAAAAAAAgAHABQAAwABBAkAAQAoABsAAwABBAkAAgAOAENGbGF5ZXIgRml4dHVyZSBCbG9ja1JlZ3VsYXIARgBsAGEAeQBlAHIAIABGAGkAeAB0AHUAcgBlACAAQgBsAG8AYwBrAFIAZQBnAHUAbABhAHIAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAQIFYmxvY2s=")!

    static let ass = #"""
    [Script Info]
    ScriptType: v4.00+
    PlayResX: 320
    PlayResY: 180
    [V4+ Styles]
    Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
    Style: Block,Flayer Fixture Block,80,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,5,10,10,10,1
    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
    Dialogue: 0,0:00:00.00,0:00:04.00,Block,,0,0,0,,{\pos(160,90)}\#u{E000}
    """#

    @Test func theFontsFolderIsFoundBesideTheSubtitleThenTheVideo() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-fonts-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let show = root.appendingPathComponent("Show"), subs = show.appendingPathComponent("Subs")
        try FileManager.default.createDirectory(at: subs, withIntermediateDirectories: true)
        let video = show.appendingPathComponent("01.mkv"), subtitle = subs.appendingPathComponent("01.ass")
        #expect(MPVBackend.subtitleFontsDirectory(near: [subtitle, video]) == nil)
        // A folder without font files is not a fonts folder.
        try FileManager.default.createDirectory(at: subs.appendingPathComponent("Fonts"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: subs.appendingPathComponent("Fonts/readme.txt"))
        #expect(MPVBackend.subtitleFontsDirectory(near: [subtitle, video]) == nil)
        // One level above the subtitle (the release folder) counts for the subtitle.
        try FileManager.default.createDirectory(at: show.appendingPathComponent("Fonts"), withIntermediateDirectories: true)
        try Self.fixtureFont.write(to: show.appendingPathComponent("Fonts/block.ttf"))
        #expect(MPVBackend.subtitleFontsDirectory(near: [subtitle, video])?.standardizedFileURL.lastPathComponent == "Fonts")
        #expect(MPVBackend.subtitleFontsDirectory(near: [subtitle, video])?.deletingLastPathComponent().standardizedFileURL.path == show.standardizedFileURL.path)
        // The subtitle's own folder wins over the video's.
        try Self.fixtureFont.write(to: subs.appendingPathComponent("Fonts/block.otf"))
        #expect(MPVBackend.subtitleFontsDirectory(near: [subtitle, video])?.deletingLastPathComponent().standardizedFileURL.path == subs.standardizedFileURL.path)
        #expect(MPVBackend.subtitleFontsDirectory(near: [URL(string: "https://example.com/a.mkv")!]) == nil)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ffmpeg") && MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }))
    func aFontShippedInAFolderBesideTheSubtitleIsUsed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-fonts-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let movie = dir.appendingPathComponent("movie.mp4"), subtitle = dir.appendingPathComponent("movie.ass")
        try Self.ffmpeg(["-f", "lavfi", "-i", "color=black:s=320x180:r=24:d=4", "-c:v", "libx264", "-pix_fmt", "yuv420p", movie.path])
        try Self.ass.write(to: subtitle, atomically: true, encoding: .utf8)
        // Without the font the glyph cannot be drawn as the solid block.
        let missing = try await Self.whitePixels(movie: movie, subtitle: subtitle)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Fonts"), withIntermediateDirectories: true)
        try Self.fixtureFont.write(to: dir.appendingPathComponent("Fonts/FlayerFixtureBlock.ttf"))
        let shipped = try await Self.whitePixels(movie: movie, subtitle: subtitle)
        // 80 px em square scaled to the 320x180 frame: a solid block is thousands of pixels.
        #expect(shipped > 3000, "The block glyph from the Fonts folder should render solid (got \(shipped))")
        #expect(missing < shipped / 3, "Without the folder the glyph falls back (got \(missing) vs \(shipped))")
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ffmpeg") && MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }))
    func aFontAttachedToTheContainerIsUsed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-fonts-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let subtitle = dir.appendingPathComponent("track.ass"), font = dir.appendingPathComponent("block.ttf")
        let movie = dir.appendingPathComponent("attached.mkv")
        try Self.ass.write(to: subtitle, atomically: true, encoding: .utf8)
        try Self.fixtureFont.write(to: font)
        try Self.ffmpeg(["-f", "lavfi", "-i", "color=black:s=320x180:r=24:d=4", "-i", subtitle.path,
                         "-attach", font.path, "-metadata:s:t", "mimetype=application/x-truetype-font",
                         "-map", "0", "-map", "1", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:s", "copy",
                         "-disposition:s:0", "default", movie.path])
        try FileManager.default.removeItem(at: font)
        let attached = try await Self.whitePixels(movie: movie, subtitle: nil)
        #expect(attached > 3000, "The block glyph from the MKV attachment should render solid (got \(attached))")
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ffmpeg") && MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }))
    func aFontAttachedToTheContainerIsUsedByAnExternalSubtitle() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-fonts-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let subtitle = dir.appendingPathComponent("external.ass"), font = dir.appendingPathComponent("block.ttf")
        let movie = dir.appendingPathComponent("fonts-only.mkv")
        try Self.ass.write(to: subtitle, atomically: true, encoding: .utf8)
        try Self.fixtureFont.write(to: font)
        // The container carries the font but no subtitle stream; the subtitle is a separate file.
        try Self.ffmpeg(["-f", "lavfi", "-i", "color=black:s=320x180:r=24:d=4",
                         "-attach", font.path, "-metadata:s:t", "mimetype=application/x-truetype-font",
                         "-map", "0", "-c:v", "libx264", "-pix_fmt", "yuv420p", movie.path])
        try FileManager.default.removeItem(at: font)
        let shared = try await Self.whitePixels(movie: movie, subtitle: subtitle)
        #expect(shared > 3000, "An external subtitle uses the fonts attached to the video (got \(shared))")
    }

    private static func whitePixels(movie: URL, subtitle: URL?) async throws -> Int {
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth: 320, frameHeight: 180))
        do {
            try await backend.load(url: movie, autoplay: false)
            try await backend.waitUntilReady()
            if let subtitle { try await backend.loadSubtitle(url: subtitle) }
            try await backend.seek(to: 1)
            var best = 0
            let deadline = Date().addingTimeInterval(3)
            repeat {
                if let frame = try await backend.softwareFrame() {
                    let data = frame.rgba
                    let white = stride(from: 0, to: data.count, by: 4).reduce(0) { n, i in
                        n + ((data[i] > 200 && data[i + 1] > 200 && data[i + 2] > 200) ? 1 : 0)
                    }
                    best = max(best, white)
                    if best > 3000 { break }
                }
                try await Task.sleep(nanoseconds: 30_000_000)
            } while Date() < deadline
            await backend.close()
            return best
        } catch { await backend.close(); throw error }
    }

    private static func ffmpeg(_ arguments: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + arguments
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw MPVBackendError.operation("FFmpeg test fixture failed") }
    }
}
