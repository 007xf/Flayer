import Foundation

/// Typed bridge from catalog actions to the active mpv core. The runtime never
/// downcasts its controller; the coordinator injects this object instead.
///
/// - Property writes go through `MPVBackend.setProperty` (validated names, libmpv
///   typed API, never a command string).
/// - Filter fragments are placed in labelled slots that the coordinator composes
///   with its own adjustment filters, so one feature cannot wipe another's `vf`/`af`.
/// - Written values are cached so menu check marks can be answered synchronously.
///   mpv keeps global options across files in the persistent core, so the cache is
///   kept until the engine instance changes.
@MainActor
public final class CommandMPVServices {
    private weak var coordinator: PlaybackCoordinator?
    private var cache: [String: String] = [:]
    private var cachedCore: ObjectIdentifier?

    public init(coordinator: PlaybackCoordinator) {
        self.coordinator = coordinator
    }

    /// The mpv core when mpv is the active engine with media loaded.
    public var activeCore: MPVBackend? {
        guard let c = coordinator, c.model.engine == .mpv, let core = c.mpv else { return nil }
        return core
    }

    public var isAvailable: Bool { activeCore != nil }

    /// True when the OpenGL display surface (not the software test surface) is active.
    public var supportsGPU: Bool { isAvailable && coordinator?.configuration.softwareRendering == false }

    public var unavailableReason: String { FL("此功能需要 mpv 内核，请先打开媒体或切换到 mpv") }

    public func cached(_ name: String) -> String? {
        syncCore()
        return cache[name]
    }

    public func set(_ name: String, _ value: String) async throws {
        guard let core = activeCore else { throw unavailable() }
        try await core.setProperty(name, string: value)
        syncCore()
        cache[name] = value
    }

    public func set(_ name: String, flag: Bool) async throws {
        guard let core = activeCore else { throw unavailable() }
        try await core.setProperty(name, flag: flag)
        syncCore()
        cache[name] = flag ? "yes" : "no"
    }

    public func set(_ name: String, number: Double) async throws {
        guard let core = activeCore else { throw unavailable() }
        try await core.setProperty(name, double: number)
        syncCore()
        cache[name] = String(number)
    }

    public func string(_ name: String) async -> String? {
        guard let core = activeCore else { return nil }
        return try? await core.propertyString(name)
    }

    public func double(_ name: String) async -> Double? {
        guard let core = activeCore else { return nil }
        return try? await core.propertyDouble(name)
    }

    public func command(_ arguments: [String]) async throws {
        guard let core = activeCore else { throw unavailable() }
        try await core.performCommand(arguments)
    }

    /// Current fragment in a labelled video filter slot.
    public func videoFilter(_ label: String) -> String? { coordinator?.auxiliaryVideoFilters[label] }
    public func audioFilter(_ label: String) -> String? { coordinator?.auxiliaryAudioFilters[label] }

    /// Sets (or clears with nil/empty) a labelled lavfi fragment and re-composes `vf`.
    /// Labels order the chain: "10-…" runs before "90-…".
    public func setVideoFilter(_ label: String, _ fragment: String?) async throws {
        guard let c = coordinator else { throw unavailable() }
        guard isAvailable else { throw unavailable() }
        let previous = c.auxiliaryVideoFilters[label]
        c.auxiliaryVideoFilters[label] = (fragment?.isEmpty ?? true) ? nil : fragment
        do { try await c.applyComposedVideoFilters() }
        catch { c.auxiliaryVideoFilters[label] = previous; throw error }
    }

    /// Sets (or clears) a labelled lavfi audio fragment and re-composes `af`.
    public func setAudioFilter(_ label: String, _ fragment: String?) async throws {
        guard let c = coordinator else { throw unavailable() }
        guard isAvailable else { throw unavailable() }
        let previous = c.auxiliaryAudioFilters[label]
        c.auxiliaryAudioFilters[label] = (fragment?.isEmpty ?? true) ? nil : fragment
        do { try await c.applyComposedAudioFilters() }
        catch { c.auxiliaryAudioFilters[label] = previous; throw error }
    }

    private func syncCore() {
        let identity = coordinator?.mpv.map(ObjectIdentifier.init)
        if identity != cachedCore { cache.removeAll(); cachedCore = identity }
    }

    private func unavailable() -> FlayerError {
        FlayerError(category: .engineUnavailable, message: unavailableReason, recoveries: [.switchEngine(.mpv)])
    }
}

extension PlaybackCoordinator {
    /// Joins a base mpv filter string with labelled lavfi fragments in label order.
    /// Appends a native mpv filter (e.g. `vapoursynth=…`) after the lavfi chain.
    nonisolated public static func appendMPVFilter(_ filters: String, _ extra: String?) -> String {
        guard let extra, !extra.isEmpty else { return filters }
        return filters.isEmpty ? extra : filters + "," + extra
    }

    nonisolated public static func composeFilters(_ base: String, extra: [String: String]) -> String {
        var fragments: [String] = []
        if base.hasPrefix("lavfi=["), base.hasSuffix("]") {
            fragments.append(String(base.dropFirst(7).dropLast()))
        } else if !base.isEmpty {
            fragments.append(base)
        }
        fragments += extra.keys.sorted().compactMap { extra[$0] }.filter { !$0.isEmpty }
        guard !fragments.isEmpty else { return "" }
        let graph = fragments.joined(separator: ",")
        // Labelled sub-graphs ([a][b]) would end mpv's bracket quoting early; use length quoting.
        if graph.contains("[") || graph.contains("]") { return "lavfi=%\(graph.utf8.count)%" + graph }
        return "lavfi=[" + graph + "]"
    }

    /// Re-applies the composed `vf` (base adjustments + auxiliary fragments).
    func applyComposedVideoFilters() async throws {
        guard model.engine == .mpv, let core = mpv else { return }
        let filters = PlaybackCoordinator.appendMPVFilter(PlaybackCoordinator.composeFilters(PlaybackFilterBuilder.videoFilters(currentVideoAdjustments),
                                                         extra: auxiliaryVideoFilters), configuration.extraMPVVideoFilter)
        if !configuration.softwareRendering {
            try await core.setProperty("hwdec", string: mpvHWDec(deinterlace: advancedMedia.nativeDeinterlaceMode(base: currentVideoAdjustments.deinterlace)))
        }
        try await core.setProperty("vf", string: filters)
    }

    /// Re-applies the composed `af` (EQ/normalizer + advanced DSP + auxiliary fragments).
    func applyComposedAudioFilters() async throws {
        guard model.engine == .mpv, let core = mpv else { return }
        guard !currentAudioSettings.passthrough else {
            throw FlayerError(category: .unsupportedFormat, message: FL("音频直通时无法进行 PCM 音效处理"))
        }
        try await audioFilterGate.run {
            let filters = try advancedMedia.composedAudioFilters(base: currentAudioSettings)
            try await core.setProperty("af", string: filters)
        }
    }
}
