import Foundation
import Testing
@testable import Flayer

@Suite("Native audio filter measurement", .serialized)
struct PlaybackAudioIntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RUN_AUDIO_TEST"] == "1"))
    func tenBandEqualizerChangesActualPCMAtOneKilohertz() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-audio-measurement-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let input = folder.appendingPathComponent("01 synthetic 1kHz.wav")
        let generated = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "sine=frequency=1000:sample_rate=48000:duration=2", "-c:a", "pcm_s16le", input.path])
        #expect(generated.status == 0)
        let baseline = try await render(input: input, output: folder.appendingPathComponent("02 baseline.wav"), settings: .init(), ffmpeg: ffmpeg)
        var boosted = FlayerAudioSettings(); boosted.equalizerEnabled = true; boosted.equalizerGains[5] = 6
        let equalized = try await render(input: input, output: folder.appendingPathComponent("03 equalized.wav"), settings: boosted, ffmpeg: ffmpeg)
        let gain = 20 * log10(equalized / baseline)
        #expect((5.7...6.3).contains(gain), "Actual mpv PCM should gain approximately 6dB at the selected 1kHz center; measured \(gain)dB")
        if let path = ProcessInfo.processInfo.environment["FLAYER_AUDIO_RESULT"] {
            let result: [String: Any] = ["date": "2026-10-28", "passed": (5.7...6.3).contains(gain), "source": "synthetic 1kHz sine, 48kHz PCM, 2 seconds", "output": "mpv ao=pcm WAV, no loudspeaker output", "filter": try PlaybackFilterBuilder.audioFilters(boosted), "baselineRMS": baseline, "equalizedRMS": equalized, "measuredGainDecibels": gain, "expectedGainDecibels": 6]
            try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RUN_AUDIO_TEST"] == "1"))
    func twentyBandEqualizerChangesActualPCMAtItsCenterFrequency() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-audio-20band-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let frequency = 20 * pow(1000, Double(11) / 19)
        let input = folder.appendingPathComponent("01 center tone.wav")
        let generated = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "sine=frequency=\(frequency):sample_rate=48000:duration=2", "-c:a", "pcm_s16le", input.path])
        #expect(generated.status == 0)
        let baseline = try await render(input: input, output: folder.appendingPathComponent("02 baseline.wav"), settings: .init(), ffmpeg: ffmpeg)
        var boosted = FlayerAudioSettings(); boosted.equalizerEnabled = true
        boosted.equalizerGains = Array(repeating: 0, count: 20); boosted.equalizerGains[11] = 6
        let equalized = try await render(input: input, output: folder.appendingPathComponent("03 equalized.wav"), settings: boosted, ffmpeg: ffmpeg)
        let gain = 20 * log10(equalized / baseline)
        #expect((5.7...6.3).contains(gain), "Actual 20-band mpv PCM gain should be approximately 6dB; measured \(gain)dB")
        if let path = ProcessInfo.processInfo.environment["FLAYER_AUDIO_20BAND_RESULT"] {
            let result: [String: Any] = ["date": "2026-10-28", "passed": (5.7...6.3).contains(gain), "centerFrequencyHz": frequency, "equalizerBandCount": 20, "bandIndex": 11, "source": "synthetic center-frequency sine, 48kHz PCM, 2 seconds", "output": "mpv ao=pcm WAV, no loudspeaker output", "filter": try PlaybackFilterBuilder.audioFilters(boosted), "baselineRMS": baseline, "equalizedRMS": equalized, "measuredGainDecibels": gain, "expectedGainDecibels": 6]
            try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    private func render(input: URL, output: URL, settings: FlayerAudioSettings, ffmpeg: URL) async throws -> Double {
        let core = try MPVBackend(configuration: .init(audioEnabled: true))
        do {
            // Override before loading any file, then require the configured
            // device to be PCM. A failed option write exits without playing.
            try await core.setProperty("options/ao", string: "pcm")
            try await core.setProperty("ao-pcm-file", string: output.path)
            try await core.setProperty("ao-pcm-waveheader", flag: true)
            let ao = try await core.propertyString("options/ao")
            #expect(ao?.contains("pcm") == true)
            guard ao?.contains("pcm") == true else { throw MPVBackendError.invalidInput("PCM output was not selected") }
            try await core.setProperty("af", string: PlaybackFilterBuilder.audioFilters(settings))
            try await core.setVolume(100)
            try await core.load(url: input, autoplay: false)
            try await core.waitUntilReady()
            try await core.play()
            for _ in 0..<500 {
                let state = await core.playbackSnapshot().state
                if state == .ended { break }
                if state == .failed { throw MPVBackendError.operation("Synthetic audio failed") }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect((await core.playbackSnapshot()).state == .ended)
            await core.close()
        } catch { await core.close(); throw error }
        let decoded = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-i", output.path, "-ss", "0.25", "-t", "1.5", "-ac", "1", "-f", "f32le", "-"])
        #expect(decoded.status == 0)
        guard decoded.status == 0, decoded.stdout.count >= 1000, decoded.stdout.count % 4 == 0 else { throw MPVBackendError.operation("No valid measured PCM output") }
        var sum = 0.0
        decoded.stdout.withUnsafeBytes { bytes in
            for index in stride(from: 0, to: bytes.count, by: 4) {
                let bits = UInt32(bytes[index]) | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2]) << 16 | UInt32(bytes[index + 3]) << 24
                let value = Double(Float(bitPattern: bits)); sum += value * value
            }
        }
        return sqrt(sum / Double(decoded.stdout.count / 4))
    }
}
