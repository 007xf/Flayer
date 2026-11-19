import Foundation

// Where the audio data files of the application live (audio-spec 12.4): the surround data file and, for the
// `headphone` fallback, a folder of per-speaker impulse responses. One locator, so the answer is the same
// everywhere: the environment variable `FLAYER_AUDIO_DATA_DIR` (tests and development) wins, else the
// `AudioData` folder inside the application's resources, else nothing. The file names are constants here and
// nowhere else. No CoreAudio, no mpv; the only effects are file-system reads, and the pure parts take their
// inputs as parameters.

public enum AudioDataLocator {
    /// Tests and development point this at a folder; the application never sets it.
    public static let environmentVariable = "FLAYER_AUDIO_DATA_DIR"
    /// The folder inside `Contents/Resources` that the packager fills.
    public static let bundleFolderName = "AudioData"
    /// The one surround data file: SADIE II, subject D1 (Neumann KU100), 48 kHz, 256 taps, a 193-position
    /// subset of the original made so that mpv's graph rebuild on every seek stays fast (audio-spec 12.4a).
    /// Nothing may depend on the file's size: the subset can be replaced by another file of the same convention.
    public static let sofaFileName = "SADIE-II-D1-KU100-48k-subset.sofa"
    /// The folder of the `headphone` fallback inside the data folder (nothing is bundled there in 0.3.0).
    public static let hrirFolderName = "hrir"

    /// The data folder, or nil. A set variable is taken at its word: when it names something that is not a
    /// folder the answer is nil, not the bundle (a test that points it at an empty place gets "no data").
    public static func directory(environment: [String: String], resourceURL: URL?,
                                 isDirectory: (URL) -> Bool = AudioDataLocator.isDirectory) -> URL? {
        if let value = environment[environmentVariable]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            let url = URL(fileURLWithPath: value, isDirectory: true)
            return isDirectory(url) ? url : nil
        }
        guard let resourceURL else { return nil }
        let url = resourceURL.appendingPathComponent(bundleFolderName, isDirectory: true)
        return isDirectory(url) ? url : nil
    }

    /// The folder for this process.
    public static func current() -> URL? {
        directory(environment: ProcessInfo.processInfo.environment, resourceURL: Bundle.main.resourceURL)
    }

    public static func sofaFile(in directory: URL) -> URL {
        directory.appendingPathComponent(sofaFileName, isDirectory: false)
    }

    public static func hrirDirectory(in directory: URL) -> URL {
        directory.appendingPathComponent(hrirFolderName, isDirectory: true)
    }

    /// `FL.wav`: the impulse-response file of one speaker, a stereo WAV (left ear, right ear) at 48 kHz.
    public static func speakerFile(_ channel: String, in hrirDirectory: URL) -> URL {
        hrirDirectory.appendingPathComponent(channel + ".wav", isDirectory: false)
    }

    public static func isDirectory(_ url: URL) -> Bool {
        var flag: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &flag) && flag.boolValue
    }
}

/// Cheap checks of a data file before a graph names it: an `amovie` or `sofalizer` that cannot read its file ends the
/// audio of the whole file in mpv (audio-09 section 3.3), so a file is used only when it exists, can be read and starts
/// like the kind of file it must be. This cannot prove the file is good; the runtime failure path covers the rest.
public enum AudioDataValidation {
    /// The signature of an HDF5 file; every SOFA file mpv's libmysofa reads is one.
    static let hdf5Signature: [UInt8] = [0x89, 0x48, 0x44, 0x46, 0x0D, 0x0A, 0x1A, 0x0A]

    private static func head(_ url: URL, count: Int) -> Data? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue,
              FileManager.default.isReadableFile(atPath: url.path),
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: count), data.count == count else { return nil }
        return data
    }

    /// A readable file that begins with the HDF5 signature.
    public static func isSOFAFile(_ url: URL) -> Bool {
        head(url, count: hdf5Signature.count).map { Array($0) == hdf5Signature } ?? false
    }

    /// What a WAV header says.
    public struct WAVFormat: Equatable, Sendable {
        public var channels: Int
        public var sampleRate: Int
    }

    /// The channel count and sample rate of a readable RIFF/RF64 WAVE file, read from its `fmt ` chunk (found in the
    /// first 4 KiB, so a leading `LIST` chunk is fine); nil when the file is missing, unreadable or not a WAV.
    public static func wavFormat(_ url: URL) -> WAVFormat? {
        guard let data = head(url, count: 12) else { return nil }
        let bytes = Array(data)
        let magic = String(decoding: bytes[0..<4], as: UTF8.self)
        guard magic == "RIFF" || magic == "RF64", String(decoding: bytes[8..<12], as: UTF8.self) == "WAVE",
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let all = try? handle.read(upToCount: 4096) else { return nil }
        let b = Array(all)
        func u32(_ at: Int) -> Int { Int(b[at]) | Int(b[at + 1]) << 8 | Int(b[at + 2]) << 16 | Int(b[at + 3]) << 24 }
        func u16(_ at: Int) -> Int { Int(b[at]) | Int(b[at + 1]) << 8 }
        var offset = 12
        while offset + 8 <= b.count {
            let id = String(decoding: b[offset..<offset + 4], as: UTF8.self)
            let size = u32(offset + 4)
            if id == "fmt " {
                guard offset + 8 + 8 <= b.count else { return nil }
                return WAVFormat(channels: u16(offset + 10), sampleRate: u32(offset + 12))
            }
            offset += 8 + size + (size & 1)
        }
        return nil
    }
}
