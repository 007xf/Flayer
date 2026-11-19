import Foundation

/// The production surround capability. The state is decided once per launch, from `lavfiFilterAvailable` of the loaded libavfilter and
/// the data files, the first time anyone asks after a libavfilter is loaded (before the first mpv core exists the runtime's filters
/// cannot be asked, and nothing is available meanwhile; that answer is not remembered). After that the answer never changes, except
/// that a refusal gives the provider up (`reportRefusal`): by the dry run of the graph (`preflight`) or by mpv itself.
@MainActor
final class LaunchSurroundProvider: AudioSurroundProviding {
    private let lookup: (String) -> Bool?
    private let dataDirectory: () -> URL?
    private let dryRun: (String, Int, Int) async -> AudioSurroundPreflight.Outcome
    private let now: () -> Date
    /// A run that could not be done is not repeated for this long: a hanging helper must not stall every plan.
    static let retryAfterCouldNotRun: TimeInterval = 30
    private var decided: AudioSurroundResolution?
    private var ran: [String: Bool] = [:]
    private var couldNotRunAt: Date?

    init(lookup: @escaping (String) -> Bool? = { MPVBackend.lavfiFilterAvailable($0) },
         dataDirectory: @escaping () -> URL? = { AudioDataLocator.current() },
         dryRun: @escaping (String, Int, Int) async -> AudioSurroundPreflight.Outcome = { await AudioSurroundPreflight.outcome(graph: $0, channels: $1, sampleRate: $2) },
         now: @escaping () -> Date = { Date() }) {
        self.lookup = lookup; self.dataDirectory = dataDirectory; self.dryRun = dryRun; self.now = now
    }

    /// The decision, with what the settings pane says about it.
    var resolution: AudioSurroundResolution {
        if let decided { return decided }
        guard let filters = AudioSurroundFilters.read(lookup) else { return .unavailable }
        let result = AudioSurroundResolver.resolve(filters: filters, dataDirectory: dataDirectory())
        decided = result
        return result
    }

    /// The decided provider, as long as the files it names are still there and still pass their checks (read again at every plan: a few bytes).
    /// A file that went missing after the decision is not used for the plan; it is not given up for good.
    var provider: AudioSurroundProvider {
        let chosen = resolution.provider
        return Self.filesStillUsable(chosen) ? chosen : .unavailable
    }

    private static func filesStillUsable(_ provider: AudioSurroundProvider) -> Bool {
        switch provider {
        case .unavailable: return true
        case .sofalizer(let path): return AudioDataValidation.isSOFAFile(URL(fileURLWithPath: path))
        case .headphoneFallback(let files): return files.values.allSatisfy { AudioDataValidation.wavFormat(URL(fileURLWithPath: $0)) != nil }
        case .headphoneSpeakers(let files): return files.values.allSatisfy { AudioDataValidation.wavFormat(URL(fileURLWithPath: $0)) != nil }
        }
    }

    func preflight(graph: String, channels: Int, sampleRate: Int) async -> AudioSurroundPreflight.Outcome {
        if let known = ran[graph] { return known ? .passed : .failed }
        if let at = couldNotRunAt, now().timeIntervalSince(at) < Self.retryAfterCouldNotRun { return .couldNotRun }
        let result = await dryRun(graph, channels, sampleRate)
        switch result {
        case .passed: ran[graph] = true; couldNotRunAt = nil
        case .failed: ran[graph] = false; couldNotRunAt = nil
        case .couldNotRun: couldNotRunAt = now()
        }
        return result
    }

    func reportRefusal() -> Bool {
        let current = resolution
        guard current.provider != .unavailable else { return false }
        decided = AudioSurroundResolution(provider: .unavailable, availability: .refused, sofaFile: current.sofaFile)
        return true
    }
}
