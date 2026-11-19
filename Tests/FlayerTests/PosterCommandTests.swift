import Foundation
import ImageIO
import Testing
@testable import Flayer

@Suite("Poster command", .serialized)
struct PosterCommandTests {
    @Test func argumentsAreChecked() throws {
        let request = try PosterCommand.parse(["--input", "/a/b.mkv", "--offline", "--out", "/tmp/x.png"])
        #expect(request.input == "/a/b.mkv" && request.offline && request.out == "/tmp/x.png" && request.width == 600)
        #expect(try PosterCommand.parse(["--input", "a", "--out", "b", "--width", "300"]).width == 300)
        for bad in [["--input", "a"], ["--out", "b"], ["--input", "a", "--out", "b", "--width", "5"], ["--input", "a", "--input", "b", "--out", "c"],
                    ["--input", "a", "--out", "b", "--wat", "1"], ["input", "a"], ["--input"]] {
            #expect(throws: PosterCommand.Failure.self) { try PosterCommand.parse(bad) }
        }
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func theCommandWritesAPNGAndReportsTheSource() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("postercmd")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Show/Night Shift S02E05 1080p.mkv")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await ArtworkTestSupport.makeVideo(at: file, seconds: 4)
        let out = folder.appendingPathComponent("poster.png")
        var request = PosterCommand.Request()
        request.input = file.path; request.out = out.path; request.offline = true
        let json = try await PosterCommand.run(request)
        #expect(json["source"] as? String == "generated" && json["title"] as? String == "Night Shift")
        #expect(json["season"] as? Int == 2 && json["episode"] as? Int == 5 && json["kind"] as? String == "series")
        #expect(json["seriesKey"] as? String == "nightshift" && json["year"] is NSNull)
        #expect((json["timingsMilliseconds"] as? [String: Double])?["total"] != nil)
        #expect((json["online"] as? [String: Any])?["requests"] as? Int == 0)
        let data = try Data(contentsOf: out)
        #expect(Array(data.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == 600 && properties[kCGImagePropertyPixelHeight] as? Int == 900)
        // The command opens no library: nothing but the picture was written next to it.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["Show", "poster.png"])
    }

    @Test func aRemoteAddressGivesTheTitleOnlyPoster() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("postercmd")
        defer { try? FileManager.default.removeItem(at: folder) }
        var request = PosterCommand.Request()
        request.input = "smb://nas.local/media/Zero.Gravity.Diaries.2011.mkv"; request.out = folder.appendingPathComponent("p.png").path
        request.offline = true   // this test is about the title-only poster; it must not reach the network
        let json = try await PosterCommand.run(request)
        #expect(json["source"] as? String == "generated" && json["frame"] as? String == "no local file")
        #expect(json["year"] as? Int == 2011 && json["title"] as? String == "Zero Gravity Diaries")
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func aSideCarPosterIsReportedAsSuch() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("postercmd")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Side Car (2013).mp4")
        try await ArtworkTestSupport.makeVideo(at: file, seconds: 2)
        try ArtworkTestSupport.jpeg(width: 500, height: 750, seed: 4).write(to: folder.appendingPathComponent("poster.jpg"))
        var request = PosterCommand.Request()
        request.input = file.path; request.out = folder.appendingPathComponent("out.png").path
        request.offline = true   // never reach the network from a test
        let json = try await PosterCommand.run(request)
        #expect(json["source"] as? String == "sidecar" && json["frame"] == nil)
    }

    @Test func badInputIsRefusedWithAMessage() async throws {
        var request = PosterCommand.Request()
        request.input = "/definitely/not/here.mkv"; request.out = "/tmp/never.png"
        await #expect(throws: PosterCommand.Failure.self) { try await PosterCommand.run(request) }
        let folder = try ArtworkTestSupport.scratchFolder("postercmd")
        defer { try? FileManager.default.removeItem(at: folder) }
        request.input = "smb://nas/a.mkv"; request.out = folder.appendingPathComponent("missing-dir/x.png").path
        await #expect(throws: PosterCommand.Failure.self) { try await PosterCommand.run(request) }
        request.out = folder.path
        await #expect(throws: PosterCommand.Failure.self) { try await PosterCommand.run(request) }
    }
}
