import Foundation

// The small protocols around the outside world that `AudioEffectController` needs (the player, the clock, the
// surround capability), so that tests can fake all of them. Same role as `PictureEffectSignals.swift`.

struct AudioEffectTimer {
    let cancel: () -> Void
}

/// Monotonic time and one-shot timers.
@MainActor protocol AudioEffectScheduling: AnyObject {
    var now: TimeInterval { get }
    func schedule(after seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) -> AudioEffectTimer
}

@MainActor final class LiveAudioEffectScheduler: AudioEffectScheduling {
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    func schedule(after seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) -> AudioEffectTimer {
        let task = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            if !Task.isCancelled { work() }
        }
        return AudioEffectTimer(cancel: { task.cancel() })
    }
}

/// Where the headphone surround comes from, as far as the controller is concerned. The answer is decided once per launch
/// (`LaunchSurroundProvider`) after checking the runtime's filters and the data files; a provider the runtime then refuses is
/// given up for the rest of the launch, so that no file loses its audio twice.
@MainActor protocol AudioSurroundProviding: AnyObject {
    var provider: AudioSurroundProvider { get }
    /// The decision with its reason (the settings pane names the finer states). Providers without a locator derive it from `provider`.
    var resolution: AudioSurroundResolution { get }
    /// The runtime refused a graph that this provider's instance was part of. The provider gives itself up (its `provider` becomes
    /// `.unavailable`) and answers whether anything changed, so that the controller plans again without the instance.
    func reportRefusal() -> Bool
    /// Whether the runtime can build this surround graph for a stream of `channels` channels (a dry run, once per graph). A graph that cannot be
    /// built is not written: mpv would not apply it while a file plays and the next file would lose its audio.
    /// `couldNotRun` (no helper, a timeout) is not a refusal: the instance is left out for this plan only and the next plan tries again.
    func preflight(graph: String, channels: Int, sampleRate: Int) async -> AudioSurroundPreflight.Outcome
}

extension AudioSurroundProviding {
    var resolution: AudioSurroundResolution {
        let chosen = provider
        let availability: AudioSurroundAvailability
        switch chosen {
        case .sofalizer: availability = .available
        case .headphoneFallback, .headphoneSpeakers: availability = .fallback
        case .unavailable: availability = .bothMissing
        }
        return AudioSurroundResolution(provider: chosen, availability: availability, sofaFile: nil)
    }
    func reportRefusal() -> Bool { false }
    func preflight(graph: String, channels: Int, sampleRate: Int) async -> AudioSurroundPreflight.Outcome { .passed }
}

@MainActor final class UnavailableSurroundProvider: AudioSurroundProviding {
    var provider: AudioSurroundProvider { .unavailable }
}

/// The part of the player's state the controller follows. `Equatable` so that an observation callback can tell
/// which part moved.
struct AudioEffectPlayback: Equatable, Sendable {
    enum Phase: Equatable, Sendable { case idle, playing, paused, other }
    var hasMedia = false
    var phase = Phase.idle
    var engine = FlayerEngineKind.mpv
    /// The selected audio track (any stable text), nil when there is none.
    var audioTrack: String?
    /// The channel count the player model reports for the audio (changes when the layout changes mid-stream).
    var audioChannels: Int?
    var isLive = false
    var sourceURL: URL?
    var isPlaying: Bool { phase == .playing }
}

/// One reading of the loudness meter instance.
struct AudioMeterSample: Equatable, Sendable {
    /// EBU short-term loudness (3 s window) in LUFS; ebur128 reports about -120 until enough audio exists.
    var shortTerm: Double
    var momentary: Double?
}

/// What changes to the labelled instances one apply makes.
struct AudioChainChanges: Equatable, Sendable {
    var graphs: [AudioChainLabel: String] = [:]
    var remove: [AudioChainLabel] = []
    /// Write `af` even when nothing differs (a new core, a new file).
    var force = false
    var isEmpty: Bool { graphs.isEmpty && remove.isEmpty && !force }
}

/// The terms of the delay ledger that are not the user's own (the user's part belongs to the existing delay control).
struct AudioDelayTerms: Equatable, Sendable {
    var deviceOffset = 0.0
    var filterLatency = 0.0
    var shift: Double { AudioDelayLedger(userDelay: 0, deviceOffset: deviceOffset, filterLatency: filterLatency).audioDelay }
}

/// The player as the controller sees it. Production: `CoordinatorAudioEffectHost`; tests use a fake.
@MainActor protocol AudioEffectHost: AnyObject {
    /// Identity of the mpv core, so a new core is written again from scratch.
    var coreIdentity: ObjectIdentifier? { get }
    var playback: AudioEffectPlayback { get }
    var passthrough: Bool { get }
    /// The user's output-layout setting is 自动.
    var userChannelsAutomatic: Bool { get }
    /// The output device the user picked in the settings (UID), nil for 跟随系统.
    var selectedOutputUID: String? { get }
    /// The facts of the open item; nil when nothing is open. `channelCount` is 0 until the layout is known.
    func contentFacts() async -> AudioContentFacts?
    /// Applies the changes through the labelled-instance writer (one `af` write). `live` decides whether a stateful
    /// instance that is removed is bypassed instead. Returns what each removal did.
    func apply(_ changes: AudioChainChanges, live: Bool) async throws -> [AudioChainLabel: AudioChainRemoval]
    /// Forgets every instance without writing (passthrough and the system engine have no `af` chain to write).
    func resetChain()
    /// `af-command` to the filter inside one instance.
    func command(_ label: AudioChainLabel, command: String, argument: String, target: String?) async throws
    /// The short-term loudness of the meter instance; nil when it has nothing yet or cannot be read.
    func meterSample() async -> AudioMeterSample?
    /// `audio-channels`: stereo, `auto-safe`, or (nil) the user's own setting restored.
    func setChannels(_ request: AudioChannelRequest?) async
    /// The device and filter terms of `audio-delay`; the host writes the ledger's total when media is open.
    func setDelayTerms(_ terms: AudioDelayTerms) async
    /// After the legacy 音量标准化 migration the base graph never carries its own normaliser again.
    func setLegacyNormalizerSuppressed(_ suppressed: Bool)
    /// One on-screen notice.
    func announce(_ text: String, symbol: String?)
    /// Calls the handler when the playback phase, engine, audio track, channel count or live state change.
    func observePlayback(_ handler: @escaping @MainActor () -> Void)
    func stopObserving()
}
