import Foundation

// The surround provider's decision, the pure half. Once per launch the application asks two questions: which filters
// does the runtime's libavfilter have, and which data files are there. This file turns the answers into one of three
// states (audio-spec section 4): `sofalizer` with the SOFA file, the `headphone` fallback with per-speaker WAV files,
// or nothing. Nothing here talks to mpv: the filter answers are parameters, the files are checked on disk.

/// What the settings pane says about the surround data (audio-ui-design 2.3). `filterMissing` and `refused` have no
/// wording in the design yet; the interface stage chooses it.
public enum AudioSurroundAvailability: Equatable, Sendable {
    /// `sofalizer` and the SOFA file: the full surround.
    case available
    /// The `headphone` filter with the per-speaker files: a simpler surround.
    case fallback
    /// The runtime has `sofalizer` but the data file is missing or unreadable.
    case dataMissing
    /// The data file is there but the runtime lacks `sofalizer` (and no fallback files exist).
    case filterMissing
    /// Neither the filter nor the data.
    case bothMissing
    /// Every file passed its checks but the runtime refused the graph when it was applied; surround stays off for the
    /// rest of the launch so the file keeps its audio.
    case refused
}

public struct AudioSurroundResolution: Equatable, Sendable {
    public var provider: AudioSurroundProvider
    public var availability: AudioSurroundAvailability
    /// The data file the settings pane names when it is missing.
    public var dataFileName = AudioDataLocator.sofaFileName
    /// The SOFA file that was found and passed the checks (for display); nil otherwise.
    public var sofaFile: URL?

    public static let unavailable = AudioSurroundResolution(provider: .unavailable, availability: .bothMissing, sofaFile: nil)
}

/// Which of the runtime's filters exist. `nil` means "not known yet" (no libavfilter is loaded before the first mpv
/// core is created); the caller must not decide until the answers are known.
public struct AudioSurroundFilters: Equatable, Sendable {
    public var sofalizer: Bool
    /// `headphone`, `amovie` and `aresample`: everything the fallback graph uses.
    public var headphoneFallback: Bool
    public init(sofalizer: Bool, headphoneFallback: Bool) { self.sofalizer = sofalizer; self.headphoneFallback = headphoneFallback }

    /// Asks the loaded libavfilter through `lookup` (`MPVBackend.lavfiFilterAvailable` in the application); nil while
    /// libavfilter is not loaded.
    public static func read(_ lookup: (String) -> Bool?) -> AudioSurroundFilters? {
        guard let sofalizer = lookup("sofalizer") else { return nil }
        let names = ["headphone", "amovie", "aresample"].map { lookup($0) }
        guard !names.contains(where: { $0 == nil }) else { return nil }
        return AudioSurroundFilters(sofalizer: sofalizer, headphoneFallback: names.allSatisfy { $0 == true })
    }
}

public enum AudioSurroundResolver {
    /// The per-speaker stereo files in `hrir/` that exist, are readable WAV files, are stereo and run at 48 kHz (`headphone`
    /// does not resample an impulse response, audio-09 3.1). Only valid files are included.
    public static func speakerFiles(in dataDirectory: URL) -> [String: String] {
        let folder = AudioDataLocator.hrirDirectory(in: dataDirectory)
        var found: [String: String] = [:]
        for name in ["FL", "FR", "FC", "BL", "BR", "SL", "SR"] {
            let file = AudioDataLocator.speakerFile(name, in: folder)
            if let format = AudioDataValidation.wavFormat(file), format.channels == 2, format.sampleRate == 48000 { found[name] = file.path }
        }
        return found
    }

    /// The decision. `dataDirectory` is `AudioDataLocator.current()` (or what a test supplies).
    public static func resolve(filters: AudioSurroundFilters, dataDirectory: URL?) -> AudioSurroundResolution {
        var sofa: URL?
        if let dataDirectory {
            let candidate = AudioDataLocator.sofaFile(in: dataDirectory)
            if AudioDataValidation.isSOFAFile(candidate) { sofa = candidate }
        }
        if filters.sofalizer, let sofa {
            return AudioSurroundResolution(provider: .sofalizer(sofaPath: sofa.path), availability: .available, sofaFile: sofa)
        }
        if filters.headphoneFallback, let dataDirectory {
            let files = speakerFiles(in: dataDirectory)
            // A provider that serves neither 5.1 nor 7.1 is no provider.
            let provider = AudioSurroundProvider.headphoneSpeakers(files: files)
            if provider.serves(channels: 6) || provider.serves(channels: 8) {
                return AudioSurroundResolution(provider: provider, availability: .fallback, sofaFile: sofa)
            }
        }
        let availability: AudioSurroundAvailability
        switch (filters.sofalizer, sofa != nil) {
        case (true, false): availability = .dataMissing
        case (false, true): availability = .filterMissing
        default: availability = .bothMissing
        }
        return AudioSurroundResolution(provider: .unavailable, availability: availability, sofaFile: sofa)
    }
}
