import Foundation
import Testing
@testable import Flayer

/// Video is generated with ffmpeg test sources whose good and bad stretches are known. Without ffmpeg these
/// tests are skipped.
@Suite("Poster frame sampler", .serialized)
struct PosterFrameSamplerTests {
    private func run(_ arguments: [String]) async throws {
        let ffmpeg = try #require(ArtworkTestSupport.ffmpeg)
        let result = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-y"] + arguments, timeout: 90)
        #expect(result.status == 0, "ffmpeg: \(String(decoding: result.stderr, as: UTF8.self))")
    }

    /// 3 s black, 3 s of a colourful pattern, 4 s white.
    private func segmented(_ url: URL, middle: String = "testsrc2=s=320x240:d=3:r=10") async throws {
        try await run(["-filter_complex",
                       "color=c=black:s=320x240:d=3:r=10[a];\(middle)[b];color=c=white:s=320x240:d=4:r=10[c];[a][b][c]concat=n=3:v=1:a=0,format=yuv420p",
                       "-c:v", "mpeg4", url.path])
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func theGoodStretchIsChosenOverBlackAndWhite() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("frames")
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("segments.mp4")
        try await segmented(video)
        let outcome = await PosterFrameSampler.choose(from: video)
        let choice = try #require(outcome.choice)
        // Five positions of a 10 s file: 1.2, 2.8, 4.5, 6.2 and 8.0 s. Only 4.5 s is inside the good stretch.
        #expect(abs(choice.position - 4.5) < 0.05)
        #expect(choice.handling == .sdr)
        #expect(choice.candidates.count == 5)
        #expect(choice.candidates[0].score?.rejection == .nearBlack)
        #expect(choice.candidates[1].score?.rejection == .nearBlack)
        #expect(choice.candidates[2].score?.isAcceptable == true)
        #expect(choice.candidates[3].score?.rejection == .nearWhite)
        #expect(choice.candidates[4].score?.rejection == .nearWhite)
        #expect(choice.frame.width <= PosterFrameSampler.frameWidth && choice.frame.width >= 200)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func theChoiceIsTheSameEveryTime() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("frames")
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("segments.mp4")
        try await segmented(video)
        let first = try #require(await PosterFrameSampler.choose(from: video).choice)
        let second = try #require(await PosterFrameSampler.choose(from: video).choice)
        #expect(first.position == second.position && first.frame == second.frame)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func aFileThatIsBlackThroughoutHasNoUsableFrame() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("frames")
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("black.mp4")
        try await run(["-f", "lavfi", "-i", "color=c=black:s=320x240:d=6:r=10", "-c:v", "mpeg4", "-pix_fmt", "yuv420p", video.path])
        guard case .none(let reason, let candidates) = await PosterFrameSampler.choose(from: video) else { Issue.record("expected no frame"); return }
        #expect(reason.contains("black"))
        #expect(candidates.count == 5 && candidates.allSatisfy { $0.score?.rejection == .nearBlack })
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func letterboxBarsAreCroppedFromTheChosenFrame() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("frames")
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("letterbox.mp4")
        try await run(["-f", "lavfi", "-i", "testsrc2=s=640x360:d=5:r=10", "-vf", "pad=640:480:0:60:black,format=yuv420p", "-c:v", "mpeg4", video.path])
        let choice = try #require(await PosterFrameSampler.choose(from: video).choice)
        #expect(choice.frame.width == 640)
        // 480 high with two 60 pixel bars; compression ringing at the bar edges stays, so a few rows over 360 remain.
        #expect(choice.frame.height >= 360 && choice.frame.height <= 395, "height \(choice.frame.height)")
    }

    @Test func notALocalFileAndNoToolsGiveNoFrameWithoutAnError() async {
        let remote = await PosterFrameSampler.choose(from: URL(string: "smb://nas.local/media/film.mkv")!)
        guard case .none(let reason, _) = remote else { Issue.record("expected none"); return }
        #expect(reason == "not a local file")
        let folder = try? ArtworkTestSupport.scratchFolder("frames")
        defer { folder.map { try? FileManager.default.removeItem(at: $0) } }
        let file = folder!.appendingPathComponent("a.mkv")
        FileManager.default.createFile(atPath: file.path, contents: Data([0]))
        guard case .none(let reason2, _) = await PosterFrameSampler.choose(from: file, tools: EmbeddedCoverTools(ffprobe: nil, ffmpeg: nil)) else { Issue.record("expected none"); return }
        #expect(reason2 == "ffmpeg tools unavailable")
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func aFileThatIsNotVideoGivesNoFrame() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("frames")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("broken.mkv")
        try Data(repeating: 7, count: 4096).write(to: file)
        guard case .none = await PosterFrameSampler.choose(from: file) else { Issue.record("expected none"); return }
    }

    // MARK: HDR through the real pipeline

    /// Left half: grey of 203-nit PQ white; right half: a dark grey. Tagged PQ / BT.2020, 10-bit HEVC.
    private func hdrVideo(_ url: URL, transfer: String = "smpte2084", x265Transfer: String = "smpte2084") async throws {
        // An 8-bit grey v is limited-range code v/255 of the signal: 0x94 = 148 is code 0.58, which PQ decodes as 203 nits.
        let graph = "color=c=#949494:s=320x240:d=4:r=10[a];color=c=#282828:s=320x240:d=4:r=10[b];[a][b]hstack,setparams=color_primaries=bt2020:color_trc=\(transfer):colorspace=bt2020nc:range=tv,format=yuv420p10le"
        try await run(["-filter_complex", graph, "-c:v", "libx265", "-x265-params", "log-level=error:colorprim=bt2020:transfer=\(x265Transfer):colormatrix=bt2020nc", url.path])
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func hdrPQFramesAreToneMappedNotWashedOut() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("frames")
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("hdr.mkv")
        try await hdrVideo(video)
        let ffmpeg = try #require(ArtworkTestSupport.ffmpeg), ffprobe = try #require(ArtworkTestSupport.ffprobe)
        let info = try #require(await PosterFrameSampler.probe(video, ffprobe: ffprobe))
        #expect(info.hdrTransfer == .pq)
        let frame = try #require(await PosterFrameSampler.readFrame(video, at: 1, info: info, ffmpeg: ffmpeg))
        let row = frame.height / 2
        let left = Int(frame.pixels[(row * frame.width + frame.width / 4) * 3])
        let right = Int(frame.pixels[(row * frame.width + frame.width * 3 / 4) * 3])
        // Without tone mapping the left half would read about 148 (washed out) and the right about 40.
        #expect(left >= 215, "left \(left)")
        #expect(left - right >= 120, "left \(left) right \(right)")
        let choice = try #require(await PosterFrameSampler.choose(from: video).choice)
        #expect(choice.handling == .toneMapped(.pq))
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func sdrFramesOfTheSameShapeAreNotTouched() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("frames")
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("sdr.mp4")
        try await run(["-filter_complex", "color=c=#949494:s=320x240:d=4:r=10[a];color=c=#282828:s=320x240:d=4:r=10[b];[a][b]hstack,format=yuv420p", "-c:v", "mpeg4", video.path])
        let ffmpeg = try #require(ArtworkTestSupport.ffmpeg), ffprobe = try #require(ArtworkTestSupport.ffprobe)
        let info = try #require(await PosterFrameSampler.probe(video, ffprobe: ffprobe))
        #expect(info.hdrTransfer == nil)
        let frame = try #require(await PosterFrameSampler.readFrame(video, at: 1, info: info, ffmpeg: ffmpeg))
        let left = Int(frame.pixels[(frame.height / 2 * frame.width + frame.width / 4) * 3])
        #expect(abs(left - 0x94) <= 4, "left \(left)")
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func hlgIsDetectedAndMapped() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("frames")
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("hlg.mkv")
        try await hdrVideo(video, transfer: "arib-std-b67", x265Transfer: "arib-std-b67")
        let choice = try #require(await PosterFrameSampler.choose(from: video).choice)
        #expect(choice.handling == .toneMapped(.hlg))
    }

    @Test func localArgumentsPinProtocolWhitelistForLibraryAndFormatWhitelistForDriveBrowser() throws {
        // priv:S2: library local reads get `-protocol_whitelist file` only; drive-browser local reads
        // additionally get the exact same `-format_whitelist` as the remote path, before `-i`.
        let path = "/Volumes/Media/clip.mkv"
        let info = PosterVideoInfo()

        func optionValue(_ flag: String, in args: [String]) -> String? {
            guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
            return args[idx + 1]
        }

        let remoteProbe = PosterFrameSampler.remoteProbeArguments(address: "http://127.0.0.1:9999/tok/media")
        let remoteFormat = try #require(optionValue("-format_whitelist", in: remoteProbe))
        #expect(remoteFormat == PosterFrameSampler.safeContainerFormatWhitelist)

        // Library local reads: protocol whitelist only, NO format whitelist.
        let libProbe = PosterFrameSampler.localProbeArguments(input: path, restrictFormats: false)
        let libFrame = PosterFrameSampler.localFrameArguments(input: path, seconds: 5, info: info, restrictFormats: false)
        for args in [libProbe, libFrame] {
            let inputIdx = try #require(args.firstIndex(of: "-i"))
            let protoIdx = try #require(args.firstIndex(of: "-protocol_whitelist"))
            #expect(protoIdx < inputIdx)
            #expect(args[protoIdx + 1] == "file")
            #expect(!args.contains("-format_whitelist"), "library local reads must not restrict formats: \(args)")
        }

        // Drive-browser local reads: protocol whitelist AND the exact remote format whitelist.
        let driveProbe = PosterFrameSampler.localProbeArguments(input: path, restrictFormats: true)
        let driveFrame = PosterFrameSampler.localFrameArguments(input: path, seconds: 5, info: info, restrictFormats: true)
        for args in [driveProbe, driveFrame] {
            let inputIdx = try #require(args.firstIndex(of: "-i"))
            let protoIdx = try #require(args.firstIndex(of: "-protocol_whitelist"))
            let formatIdx = try #require(args.firstIndex(of: "-format_whitelist"))
            #expect(protoIdx < inputIdx && formatIdx < inputIdx)
            #expect(args[protoIdx + 1] == "file")
            #expect(args[formatIdx + 1] == remoteFormat)
            for dangerous in ["hls", "dash", "concat", "sdp", "rtsp"] {
                #expect(!args[formatIdx + 1].split(separator: ",").contains(Substring(dangerous)))
            }
        }
    }
}
