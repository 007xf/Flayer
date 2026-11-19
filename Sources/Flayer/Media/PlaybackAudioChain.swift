import Foundation

/// The labelled instances of the audio-effect feature (`AudioFilterChain`), written through the one composer:
/// every change re-composes the whole `af` value (base graph of the existing producers, slots, then the
/// instances in chain order) and writes it through `applyComposedAudioFilters`, the same gated path the
/// other producers use. mpv keeps an entry whose label and arguments are unchanged, so a stateful instance survives a change to any
/// other that comes after it in the chain. mpv also re-creates a stateful instance when the audio format reaching it changes (observed
/// in lab report fu-40-meter; the mechanism is inferred from experiments, not read from mpv's source), which a write in front of it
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
    /// Sets or replaces one labelled instance (an empty graph removes it).
    public func setAudioInstance(_ label: AudioChainLabel, graph: String) async throws {
        let previous = audioChain[label]
        audioChain.set(label, graph: graph)
        do { try await applyComposedAudioFilters() }
        catch { audioChain.restore(label, to: previous); throw error }
    }

    /// Removes one instance. A stateful instance in live playback is bypassed instead: removing a filter that
    /// holds buffered audio makes mpv re-seek, which a live source cannot do (audio-08 section 5.3).
    @discardableResult
    /// `live` defaults to whether the open source is a live stream.
    public func removeAudioInstance(_ label: AudioChainLabel, live: Bool? = nil) async throws -> AudioChainRemoval {
        let previous = audioChain[label]
        let result = audioChain.remove(label, live: live ?? (model.live != nil))
        guard result != .notPresent else { return result }
        do { try await applyComposedAudioFilters() }
        catch { audioChain.restore(label, to: previous); throw error }
        return result
    }

    /// Several instances in one write: the controller's way to move from one plan to the next. The `af` value is composed once, so
    /// mpv sees one change and keeps every entry whose label and text are unchanged. `force` writes even when nothing differs (a
    /// new core, a new file). A failed write puts every touched label back. Returns what each removal did.
    @discardableResult
    func updateAudioInstances(set graphs: [AudioChainLabel: String], remove labels: [AudioChainLabel], live: Bool? = nil,
                              force: Bool = false) async throws -> [AudioChainLabel: AudioChainRemoval] {
        let isLive = live ?? (model.live != nil)
        var previous: [AudioChainLabel: AudioChainInstance?] = [:]
        for label in Set(graphs.keys).union(labels) { previous[label] = audioChain[label] }
        let before = audioChain
        var removals: [AudioChainLabel: AudioChainRemoval] = [:]
        for label in labels { removals[label] = audioChain.remove(label, live: isLive) }
        for (label, graph) in graphs { audioChain.set(label, graph: graph) }
        guard force || audioChain != before else { return removals }
        do { try await applyComposedAudioFilters() }
        catch {
            for (label, instance) in previous { audioChain.restore(label, to: instance) }
            throw error
        }
        return removals
    }

    /// Forgets every instance without writing. Passthrough and the system engine have no `af` chain to write; the next
    /// write composes the base graph alone.
    func clearAudioInstancesInMemory() { audioChain = AudioFilterChain() }

    /// Bypasses (or re-enables) one instance without removing it from the list.
    public func setAudioInstanceBypassed(_ label: AudioChainLabel, _ bypassed: Bool = true) async throws {
        guard let previous = audioChain[label], previous.bypassed != bypassed else { return }
        audioChain.setBypassed(label, bypassed)
        do { try await applyComposedAudioFilters() }
        catch { audioChain.restore(label, to: previous); throw error }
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
