import Foundation
import Observation

/// The player behind `AudioEffectController`: the coordinator's model for phase, engine and tracks, mpv for the loudness meter and
/// `audio-channels`, the labelled-instance writer for the filter chain, and the content-facts provider for the programme.
@MainActor
final class CoordinatorAudioEffectHost: AudioEffectHost, AudioEffectHintReceiving {
    private weak var coordinator: PlaybackCoordinator?
    private let tracker = ObservationTracker()
    private var provider: AudioContentFactsProvider?
    /// The stored TMDB facts of the open item, looked up once per source (a database read).
    private var storedFacts: (url: URL?, facts: PosterContentFacts?)?

    init(coordinator: PlaybackCoordinator?, defaults: UserDefaults = .standard) { self.coordinator = coordinator }

    var coreIdentity: ObjectIdentifier? { coordinator?.mpv.map(ObjectIdentifier.init) }

    var playback: AudioEffectPlayback {
        guard let c = coordinator else { return AudioEffectPlayback() }
        let phase: AudioEffectPlayback.Phase
        switch c.model.phase {
        case .idle: phase = .idle
        case .playing: phase = .playing
        case .paused: phase = .paused
        default: phase = .other
        }
        return AudioEffectPlayback(hasMedia: c.model.media != nil, phase: phase, engine: c.model.engine,
                                   audioTrack: c.model.selectedTracks[.audio].map { String(describing: $0) },
                                   audioChannels: c.model.media?.audioChannels, isLive: c.model.live != nil, sourceURL: c.model.media?.sourceURL)
    }

    var passthrough: Bool { coordinator?.currentAudioSettings.passthrough ?? false }

    var userChannelsAutomatic: Bool { coordinator?.advancedMedia.audio.channels == .automatic }

    var selectedOutputUID: String? {
        guard let uid = coordinator?.currentAudioSettings.outputDeviceUID, !uid.isEmpty else { return nil }
        return uid.hasPrefix("coreaudio/") ? String(uid.dropFirst("coreaudio/".count)) : uid
    }

    func contentFacts() async -> AudioContentFacts? { await factsProvider()?.current() }

    func noteMediaServerGenres(_ names: [String], media url: URL?) { factsProvider()?.noteMediaServerGenres(names, media: url) }

    func notePosterFacts(_ facts: PosterContentFacts, media url: URL?) { factsProvider()?.notePosterFacts(facts, media: url) }

    /// The provider is made on first use, which can be a hint that arrives before the first evaluation.
    private func factsProvider() -> AudioContentFactsProvider? {
        guard provider == nil, let c = coordinator else { return provider }
        provider = AudioContentFactsProvider(inputs: c, storedFacts: { [weak self, weak c] media in
            guard let self, let c else { return nil }
            if self.storedFacts?.url != media.sourceURL {
                var facts: PosterContentFacts?
                if let url = media.sourceURL, url.isFileURL, let id = c.library.item(for: url)?.id { facts = c.library.artworkStore?.contentFacts(forMediaID: id) }
                self.storedFacts = (media.sourceURL, facts)
            }
            return self.storedFacts?.facts
        })
        return provider
    }

    func apply(_ changes: AudioChainChanges, live: Bool) async throws -> [AudioChainLabel: AudioChainRemoval] {
        guard let c = coordinator else { return [:] }
        return try await c.updateAudioInstances(set: changes.graphs, remove: changes.remove, live: live, force: changes.force)
    }

    func resetChain() { coordinator?.clearAudioInstancesInMemory() }

    func command(_ label: AudioChainLabel, command: String, argument: String, target: String?) async throws {
        try await coordinator?.sendAudioCommand(label, command: command, argument: argument, target: target)
    }

    /// Reads the tags of the meter instance. The read goes through the core's own actor, so the main thread is never blocked.
    func meterSample() async -> AudioMeterSample? {
        guard let c = coordinator, c.model.engine == .mpv, c.mpv != nil else { return nil }
        let tags = await c.audioMetadata(.mi)
        guard let short = tags["lavfi.r128.S"].flatMap(Double.init), short.isFinite else { return nil }
        return AudioMeterSample(shortTerm: short, momentary: tags["lavfi.r128.M"].flatMap(Double.init))
    }

    func setChannels(_ request: AudioChannelRequest?) async {
        guard let c = coordinator, c.model.engine == .mpv, let core = c.mpv else { return }
        let value: String
        switch request {
        case .stereo?: value = "stereo"
        case .autoSafe?: value = "auto-safe"
        case nil: value = c.advancedMedia.audio.channels.nativeLayout
        }
        try? await core.setProperty("audio-channels", string: value)
    }

    func setDelayTerms(_ terms: AudioDelayTerms) async { await coordinator?.setAudioDelayTerms(terms) }

    func setLegacyNormalizerSuppressed(_ suppressed: Bool) { coordinator?.legacyNormalizerSuppressed = suppressed }

    func announce(_ text: String, symbol: String?) { coordinator?.announceMessage(text, symbol: symbol) }

    func observePlayback(_ handler: @escaping @MainActor () -> Void) {
        guard let c = coordinator else { return }
        tracker.start(reading: {
            _ = c.model.phase; _ = c.model.engine; _ = c.model.media?.audioChannels; _ = c.model.selectedTracks[.audio]
            _ = c.model.live != nil; _ = c.model.media?.sourceURL
        }, handler)
    }

    func stopObserving() { tracker.stop() }
}
