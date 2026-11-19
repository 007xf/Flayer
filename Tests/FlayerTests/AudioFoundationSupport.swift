import Foundation
import Testing
@testable import Flayer

/// Helpers shared by the audio filter-chain tests: synthetic media made with ffmpeg, a silent libmpv
/// (`ao=pcm` into a scratch file, or the real-time `ao=null`) and PCM measurement. Nothing here plays
/// sound out loud or touches the system volume or the default output device.
enum AudioTestSupport {
    /// libmpv and the ffmpeg helper are both present (the same gate the other native tests use).
    static var nativeAvailable: Bool {
        MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }
            && BackendToolLocator.executable("ffmpeg") != nil && BackendToolLocator.executable("ffprobe") != nil
    }

    enum Layout: String {
        case stereo, surround51 = "5.1", surround71 = "7.1"
        var channels: Int { switch self { case .stereo: 2; case .surround51: 6; case .surround71: 8 } }
    }

    enum Source {
        case sine(Double)
        case pink
        /// Silence for `seconds`, then a 1 kHz tone: for measuring where the content starts.
        case toneAfter(seconds: Double)
        /// A 1 kHz tone at 0.5 for `loud` seconds, then at 0.005: for loudness-history tests.
        case stepDown(loud: Double)
        /// A 1 kHz tone that alternates between 0.5 and 0.005 every `period` seconds: level jumps of 40 dB.
        case alternating(period: Double)
        /// A steady 1 kHz tone at the given amplitude.
        case tone(amplitude: Double)
    }

    static func makeFolder(_ tag: String = "audio") throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-\(tag)-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    /// 48 kHz 16-bit WAV of the given layout.
    @discardableResult
    static func makeMedia(in folder: URL, name: String, layout: Layout, seconds: Double, source: Source) async throws -> URL {
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let expression: String
        switch source {
        case .sine(let hertz): expression = "sine=frequency=\(hertz):sample_rate=48000:duration=\(seconds)"
        case .pink: expression = "anoisesrc=d=\(seconds):c=pink:r=48000:a=0.2"
        case .toneAfter(let start):
            expression = "aevalsrc='if(gte(t,\(start)),0.5*sin(2*PI*1000*t),0)':s=48000:d=\(seconds)"
        case .stepDown(let loud):
            expression = "aevalsrc='if(lt(t,\(loud)),0.5,0.005)*sin(2*PI*1000*t)':s=48000:d=\(seconds)"
        case .alternating(let period):
            expression = "aevalsrc='if(lt(mod(t,\(2 * period)),\(period)),0.5,0.005)*sin(2*PI*1000*t)':s=48000:d=\(seconds)"
        case .tone(let amplitude):
            expression = "aevalsrc='\(amplitude)*sin(2*PI*1000*t)':s=48000:d=\(seconds)"
        }
        let output = folder.appendingPathComponent(name)
        let made = try await BackendProcess.run(executable: ffmpeg, arguments: [
            "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", expression,
            "-af", "aformat=channel_layouts=\(layout.rawValue)", "-c:a", "pcm_s16le", output.path])
        #expect(made.status == 0, "ffmpeg could not generate \(name)")
        return output
    }

    /// What mpv wrote to the PCM file.
    struct Render {
        var failure: String?
        var channels = 0
        var sampleRate = 48000
        var samples: [Float] = []
        var af: MPVPropertyValue = .null
        var frames: Int { channels > 0 ? samples.count / channels : 0 }
        /// RMS of one channel, ignoring the first `skip` seconds.
        func rms(channel: Int? = nil, skip: Double = 0.25) -> Double {
            guard channels > 0 else { return 0 }
            let first = Int(skip * Double(sampleRate)) * channels
            var sum = 0.0, count = 0
            var index = first
            while index < samples.count {
                for c in 0..<channels where channel == nil || channel == c {
                    let v = Double(samples[index + c]); sum += v * v; count += 1
                }
                index += channels
            }
            return count > 0 ? (sum / Double(count)).squareRoot() : 0
        }
        /// Seconds at which the first channel-0 sample above `threshold` appears.
        func onset(threshold: Float = 0.02) -> Double? {
            guard channels > 0 else { return nil }
            var index = 0
            while index < samples.count {
                if abs(samples[index]) > threshold { return Double(index / channels) / Double(sampleRate) }
                index += channels
            }
            return nil
        }
    }

    /// Plays `input` to the end through a fresh libmpv whose output is a PCM file, with `af` written
    /// before the load exactly as the application does. `prepare` runs on the core before loading.
    static func renderPCM(input: URL, folder: URL, af: String? = nil,
                          prepare: (@Sendable (MPVBackend) async throws -> Void)? = nil) async throws -> Render {
        let output = folder.appendingPathComponent("render-" + UUID().uuidString + ".wav")
        var result = Render()
        let core = try MPVBackend(configuration: .init(audioEnabled: false))
        do {
            try await core.setProperty("options/ao", string: "pcm")
            try await core.setProperty("ao-pcm-file", string: output.path)
            try await core.setProperty("ao-pcm-waveheader", flag: true)
            guard try await core.propertyString("options/ao")?.contains("pcm") == true else {
                throw MPVBackendError.invalidInput("PCM output was not selected")
            }
            if let af { try await core.setProperty("af", string: af) }
            try await prepare?(core)
            do {
                try await core.setVolume(100)
                try await core.load(url: input, autoplay: false)
                try await core.waitUntilReady()
                try await core.play()
                for _ in 0..<1500 {
                    let state = await core.playbackSnapshot().state
                    if state == .ended { break }
                    if state == .failed { result.failure = "playback failed"; break }
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                if result.failure == nil, await core.playbackSnapshot().state != .ended { result.failure = "playback did not end" }
            } catch { result.failure = String(describing: error) }
            result.af = (try? await core.propertyJSON("af")) ?? .null
            await core.close()
        } catch { await core.close(); throw error }
        guard result.failure == nil else { return result }
        let probe = try #require(BackendToolLocator.executable("ffprobe")), ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let info = try await BackendProcess.run(executable: probe, arguments: ["-v", "error", "-show_entries", "stream=channels,sample_rate", "-of", "csv=p=0", output.path])
        let fields = String(decoding: info.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",")
        guard info.status == 0, fields.count >= 2, let rate = Int(fields[0]), let channels = Int(fields[1]) else {
            result.failure = "no PCM output was written"; return result
        }
        result.sampleRate = rate; result.channels = channels
        let decoded = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-i", output.path, "-f", "f32le", "-"],
                                                  outputLimit: 16 * 1024 * 1024)
        guard decoded.status == 0, decoded.stdout.count % 4 == 0 else { result.failure = "PCM could not be decoded"; return result }
        result.samples = decoded.stdout.withUnsafeBytes { raw in
            stride(from: 0, to: raw.count, by: 4).map { offset in
                Float(bitPattern: UInt32(raw[offset]) | UInt32(raw[offset + 1]) << 8 | UInt32(raw[offset + 2]) << 16 | UInt32(raw[offset + 3]) << 24)
            }
        }
        return result
    }

    /// A libmpv whose audio output is the real-time `null` driver (silent), loaded and playing.
    static func playingCore(input: URL, af: String? = nil) async throws -> MPVBackend {
        let core = try MPVBackend(configuration: .init(audioEnabled: false))
        do {
            if let af { try await core.setProperty("af", string: af) }
            try await core.setVolume(100)
            try await core.load(url: input, autoplay: false)
            try await core.waitUntilReady()
            try await core.play()
            return core
        } catch { await core.close(); throw error }
    }

    /// Polls `condition` until it holds or `timeout` seconds pass.
    static func wait(timeout: TimeInterval = 10, _ condition: () async throws -> Bool) async rethrows -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return try await condition()
    }

    /// One tag of `af-metadata/<label>` as a number.
    static func metadata(_ core: MPVBackend, _ label: String, _ key: String) async -> Double? {
        guard let value = try? await core.propertyJSON("af-metadata/" + label) else { return nil }
        return value[key].text.flatMap(Double.init)
    }
}

/// A software-rendered coordinator on a throw-away library, playlist and defaults suite.
@MainActor
final class AudioCoordinatorHarness {
    let coordinator: PlaybackCoordinator
    private let library: MediaLibrary
    private let suite: String
    private let defaults: UserDefaults

    init(folder: URL) throws {
        suite = "flayer.audio.tests." + UUID().uuidString
        defaults = try #require(UserDefaults(suiteName: suite))
        library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        coordinator = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json"), defaults: defaults),
            library: library, commandDefaults: defaults)
    }

    func close() { library.close(); defaults.removePersistentDomain(forName: suite) }
}
