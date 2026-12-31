import Foundation

/// The labelled instances of the audio-effect feature (`AudioFilterChain`), written through the one composer:
/// every change re-composes the whole `af` value (base graph of the existing producers, slots, then the
/// instances in chain order) and writes it through `mutateAudioFilters`, the same gated path the
/// other producers use. mpv keeps an entry whose label and arguments are unchanged, so a stateful instance survives a change to any
/// other that comes after it in the chain. mpv also re-creates a stateful instance when the audio format reaching it changes (observed
/// in local probe experiments; the mechanism is inferred from experiments, not read from mpv's source), which a write in front of it
/// (the equalizer on or off, a second base-graph filter, `@dmx`, `@sur`) used to cause. `AudioFilterChain.render` therefore writes a
/// format pin (`AudioEffectRecipes.formatPin`, an unlabelled `lavfi=[aformat=sample_fmts=fltp]`) directly before the first stateful
/// instance, and only when one is rendered: the instance always receives the same sample format, and those writes leave its history
/// alone (proved through this coordinator in `AudioChainFormatPinTests`, for the equalizer and the base graph with real graphs; for
/// `@dmx` and `@sur` only with layout-neutral stand-ins, see below). What the pin does not hide: a change in front of it of the
/// sample RATE or the CHANNEL LAYOUT still makes mpv re-create the instance. That covers a rate conversion, the `channel_layouts`
/// `aformat` of the advanced audio settings, and the real multichannel `@dmx` graphs (`pan=stereo|...` for 6 and 8 channels) and
/// `@sur` graphs (they end in `aformat=channel_layouts=stereo`): adding or removing them for multichannel content restarts the meter
/// (probe with the mpv CLI on a 5.1 source: -2.459 -> -63.910 LUFS). The `downmixAdded` and `surroundAdded` cases of the test use
/// stereo-to-stereo stand-ins (`volume`, an `amovie`/`amix` mix) and therefore prove the sample-format part only.
///
/// `@norm` is not protected the same way: the meter (`ebur128`) outputs packed double, so a normaliser behind an enabled `@mi`
/// receives double and one without a meter receives the pin's fltp. Adding, removing or bypassing `@mi` in front of `@norm` therefore
/// changes its input format and restarts it. `@norm` was measured with a stateful stand-in in a probe only, not natively in the test.
///
/// The instances live in memory only. A new mpv core starts with an empty chain, so the owner of an instance
/// (the audio-effect controller, in a later stage) writes it again after a core is created, as the owners of the
/// existing slots do.
extension PlaybackCoordinator {
    /// Stage after taking the same FIFO gate as every other af writer, then publish only on
    /// native success. An older failure cannot roll back a more recent edit/transport reset.
    func mutateAudioFilters<T>(_ edit: (inout AudioFilterChain, inout [String: String]) -> (T, Bool)) async throws -> T {
        let token = generation, epoch = audioChainEpoch, originalCore = mpv
        return try await audioFilterGate.run {
            @MainActor func check() throws {
                try Task.checkCancellation()
                guard token == generation, epoch == audioChainEpoch, originalCore === mpv else { throw CancellationError() }
            }
            try check()
            var chain = audioChain, slots = auxiliaryAudioFilters
            let (result, write) = edit(&chain, &slots)
            guard write else { return result }
            if (model.engine == .mpv && originalCore != nil) || scriptedAudioFilterWrite != nil {
                guard !currentAudioSettings.passthrough else {
                    throw FlayerError(category: .unsupportedFormat, message: FL("音频直通时无法进行 PCM 音效处理"))
                }
                let filters = try advancedMedia.composedAudioFilters(base: currentAudioSettings, chain: chain, auxiliary: slots)
                if let write = scriptedAudioFilterWrite { try await write(filters) }
                else if let core = originalCore { try await core.setProperty("af", string: filters) }
                // A cancelled caller must not undo an already successful write to this same
                // live graph. Transport reset, however, owns the newer graph.
                guard token == generation, epoch == audioChainEpoch, originalCore === mpv else { throw CancellationError() }
            }
            audioChain = chain
            auxiliaryAudioFilters = slots
            return result
        }
    }

    public func setAudioInstance(_ label: AudioChainLabel, graph: String) async throws {
        try await mutateAudioFilters { chain, _ in chain.set(label, graph: graph); return ((), true) }
    }

    @discardableResult
    public func removeAudioInstance(_ label: AudioChainLabel, live: Bool? = nil) async throws -> AudioChainRemoval {
        try await mutateAudioFilters { chain, _ in
            let result = chain.remove(label, live: live ?? (self.model.live != nil))
            return (result, result != .notPresent)
        }
    }

    @discardableResult
    func updateAudioInstances(set graphs: [AudioChainLabel: String], remove labels: [AudioChainLabel], live: Bool? = nil,
                              force: Bool = false) async throws -> [AudioChainLabel: AudioChainRemoval] {
        try await mutateAudioFilters { chain, _ in
            let before = chain
            var removals: [AudioChainLabel: AudioChainRemoval] = [:]
            for label in labels { removals[label] = chain.remove(label, live: live ?? (self.model.live != nil)) }
            for (label, graph) in graphs { chain.set(label, graph: graph) }
            return (removals, force || chain != before)
        }
    }

    func clearAudioInstancesInMemory() {
        audioChainEpoch &+= 1
        audioChain = AudioFilterChain()
    }

    public func setAudioInstanceBypassed(_ label: AudioChainLabel, _ bypassed: Bool = true) async throws {
        try await mutateAudioFilters { chain, _ in
            guard let previous = chain[label], previous.bypassed != bypassed else { return ((), false) }
            chain.setBypassed(label, bypassed); return ((), true)
        }
    }

    /// `af-command <label> <command> <argument> [<target>]`: changes a parameter of a running filter inside the
    /// instance without rebuilding it. `target` names a filter inside the graph (`equalizer@b1`); mpv drops
    /// the command if the graph is not initialised yet.
    public func sendAudioCommand(_ label: AudioChainLabel, command: String, argument: String, target: String? = nil) async throws {
        guard model.engine == .mpv, let core = mpv else {
            throw FlayerError(category: .engineUnavailable, message: FL("此功能需要 mpv 内核，请先打开媒体或切换到 mpv"), recoveries: [.switchEngine(.mpv)])
        }
        guard audioChain[label] != nil else { throw MPVBackendError.invalidInput("no audio instance @\(label.rawValue)") }
        try await core.performCommand(["af-command", label.rawValue, command, argument] + (target.map { [$0] } ?? []))
    }

    /// `af-metadata/<label>`: the tags a filter of the instance publishes (for the loudness meter,
    /// `lavfi.r128.S` and friends). Empty when there is no core or the instance has produced nothing yet.
    public func audioMetadata(_ label: AudioChainLabel) async -> [String: String] {
        guard model.engine == .mpv, let core = mpv, let value = try? await core.propertyJSON("af-metadata/" + label.rawValue) else { return [:] }
        guard case .object(let object) = value else { return [:] }
        return object.compactMapValues(\.text)
    }
}
