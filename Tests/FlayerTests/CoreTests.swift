import Foundation
import CoreImage
import Testing
@testable import Flayer

@Suite("Flayer core")
struct CoreTests {
    @Test func settingsRoundTrip() throws {
        var settings = AppSettings()
        settings.video.brightness = 0.25
        settings.subtitles.fontSize = 48
        settings.playback.loopMode = .all
        settings.ui.themeName = "classic"
        let data = try JSONEncoder.pretty.encode(settings)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        #expect(abs(decoded.video.brightness - 0.25) < 0.0001)
        #expect(decoded.subtitles.fontSize == 48)
        #expect(decoded.playback.loopMode == .all)
        #expect(decoded.ui.themeName == "classic")
    }

    @Test func playerTimeFormatting() {
        #expect(PlayerTime.string(from: 0) == "00:00")
        #expect(PlayerTime.string(from: 65) == "01:05")
        #expect(PlayerTime.string(from: 3725) == "1:02:05")
        #expect(PlayerTime.string(from: .nan) == "00:00")
    }

    @Test func mediaSourceDisplayTitle() {
        let file = MediaSource(url: URL(fileURLWithPath: "/tmp/example.mkv"))
        #expect(file.displayTitle == "example")
        var titled = file
        titled.title = "Custom"
        #expect(titled.displayTitle == "Custom")
        #expect(file.isLocalFile)
    }

    @Test func launchOptionsDefaults() {
        let options = LaunchOptions()
        #expect(options.files.isEmpty)
        #expect(options.autoplay)
        #expect(options.seekTo == nil)
        #expect(options.volume == nil)
    }

    @Test func commandIDsAreUnique() {
        let all = CommandID.allCases
        #expect(Set(all.map(\.rawValue)).count == all.count)
    }

    @Test func subtitleLocatorPrefersExactBasename() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let media = dir.appendingPathComponent("movie.mkv")
        FileManager.default.createFile(atPath: media.path, contents: Data())
        for name in ["movie.en.srt", "movie.srt", "other.srt"] {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data())
        }
        let matches = SubtitleLocator.candidates(for: media, settings: SubtitleSettings(), interfaceLanguage: "zh-Hans",
                                                  preferredLanguage: "")
        #expect(matches.first?.lastPathComponent == "movie.srt")
        #expect(matches.contains { $0.lastPathComponent == "movie.en.srt" })
        #expect(!matches.contains { $0.lastPathComponent == "other.srt" })
    }

    @MainActor @Test func localizationTableLoads() {
        let localization = Localization(locale: "en")
        #expect(localization.t("button.ok") == "OK")
        #expect(localization.t("menu.playPause") == "Play / Pause")
    }

    @Test func hdrToneMapperBuildsCube() {
        var hdr = HDRMetadata()
        hdr.transferFunction = "SMPTE_ST_2084_PQ"
        hdr.colorPrimaries = "ITU_R_2020"
        hdr.masteringMaxLuminance = 1000
        #expect(HDRToneMapper.shouldToneMap(mode: .auto, hdr: hdr))
        #expect(!HDRToneMapper.shouldToneMap(mode: .off, hdr: hdr))
        let cube = HDRToneMapper.makeCubeData(hdr: hdr, targetNits: 100)
        #expect(cube != nil)
        if let cube {
            #expect(cube.count == 32 * 32 * 32 * 4 * MemoryLayout<Float>.size)
        }
    }

    @Test func sphericalProjectionProducesImage() {
        let input = CIImage(color: CIColor(red: 0.5, green: 0.25, blue: 1, alpha: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: 64, height: 32))
        let output = SphericalProjectionProcessor.project(image: input, mode: .equirect360,
                                                          fovDegrees: 90, yawDegrees: 0,
                                                          pitchDegrees: 0,
                                                          canvas: CGSize(width: 64, height: 64))
        #expect(output != nil)
        if let output {
            #expect(output.extent.width == 64)
            #expect(output.extent.height == 64)
        }
    }

    @Test func ffmpegFallbackTranscodesSampleClip() async throws {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpeg) else { return }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let sample = temp.appendingPathComponent("sample.mkv")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y",
                             "-f", "lavfi", "-i", "testsrc2=duration=1:size=160x120:rate=15",
                             "-f", "lavfi", "-i", "sine=frequency=440:duration=1",
                             "-c:v", "libx264", "-c:a", "aac", "-shortest", sample.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(FFmpegTranscoder.shouldTranscode(url: sample, metadata: nil))
        let result = try await FFmpegTranscoder.transcode(source: sample, ffmpegPath: ffmpeg, audioOnly: false)
        #expect(FileManager.default.fileExists(atPath: result.outputURL.path))
        #expect(result.outputURL.pathExtension == "mp4")
    }
    @Test func openSubtitlesHashIsDeterministic() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 0xAB, count: 200_000).write(to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        let first = try SubtitleOnlineService.openSubtitlesHash(for: temp)
        let second = try SubtitleOnlineService.openSubtitlesHash(for: temp)
        #expect(first.hash == second.hash)
        #expect(first.bytes == 200_000)
        #expect(first.hash.count == 16)
    }
    @MainActor @Test func audioVisualizerProducesSpectrum() async throws {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpeg) else { return }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: temp) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y",
                             "-f", "lavfi", "-i", "sine=frequency=440:duration=2",
                             "-ac", "1", "-ar", "44100", temp.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let analyzer = AudioVisualizerAnalyzer()
        await analyzer.analyze(url: temp)
        #expect(analyzer.hasSpectrum)
        analyzer.update(time: 1.0)
        #expect(analyzer.bands.count == AudioVisualizerAnalyzer.bandCount)
        #expect(analyzer.bands.contains { $0 > 0.01 })
    }
}
