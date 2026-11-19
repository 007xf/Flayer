import Foundation

/// The labelled filter instances of the audio-effect feature, in the order the chain runs them
/// (audio-spec section 2): `@dmx` or `@sur`, `@mi`, `@norm`, `@eq`, `@dev`, `@voice`, `@night`, `@lim`.
/// They run after the base graph (one anonymous `lavfi` instance made by the existing producers).
public enum AudioChainLabel: String, CaseIterable, Sendable, Comparable {
    case dmx, sur, mi, norm, eq, dev, voice, night, lim

    /// Instances that hold state a rebuild would lose (the loudness meter's history, the normaliser's gain
    /// window). They are never rebuilt for an unrelated change, and in live playback they are bypassed
    /// instead of removed (audio-08 section 5.3).
    public var isStateful: Bool { self == .mi || self == .norm }

    public static func < (a: Self, b: Self) -> Bool {
        (allCases.firstIndex(of: a) ?? 0) < (allCases.firstIndex(of: b) ?? 0)
    }
}

/// One labelled `lavfi` instance: a filter graph and whether it is bypassed. A bypassed instance is written
/// with mpv's own disabled mark (`!`), so it stays in the list under its label and passes audio through; the
/// other instances are not rebuilt. mpv does not instantiate a disabled entry, so a stateful filter starts
/// over when it is enabled again (measured: a loudness meter restarts its history). To bypass without
/// losing state, send `af-command <label> enable 0|1` to a filter that has the timeline flag.
public struct AudioChainInstance: Equatable, Sendable {
    public var label: AudioChainLabel
    /// The ffmpeg filter graph without mpv quoting, e.g. `ebur128=metadata=1`.
    public var graph: String
    public var bypassed: Bool
    public init(label: AudioChainLabel, graph: String, bypassed: Bool = false) {
        self.label = label; self.graph = graph; self.bypassed = bypassed
    }
}

/// What a removal did.
public enum AudioChainRemoval: Equatable, Sendable {
    case notPresent, removed
    /// A stateful instance in live playback is kept, disabled.
    case bypassed
}

/// The set of labelled instances and the pure function that renders the complete `af` value. No mpv, no clock.
public struct AudioFilterChain: Equatable, Sendable {
    public private(set) var instances: [AudioChainLabel: AudioChainInstance] = [:]
    public init() {}

    public var isEmpty: Bool { instances.isEmpty }
    /// Instances that process audio (not bypassed).
    public var isActive: Bool { instances.values.contains { !$0.bypassed } }
    public var ordered: [AudioChainInstance] { instances.values.sorted { $0.label < $1.label } }
    public subscript(_ label: AudioChainLabel) -> AudioChainInstance? { instances[label] }

    /// Sets or replaces one instance; an empty graph removes it. A replaced instance is enabled again.
    public mutating func set(_ label: AudioChainLabel, graph: String) {
        guard !graph.isEmpty else { instances[label] = nil; return }
        instances[label] = AudioChainInstance(label: label, graph: graph)
    }

    /// Puts one label back as it was (nil: absent), for a write that failed.
    public mutating func restore(_ label: AudioChainLabel, to instance: AudioChainInstance?) { instances[label] = instance }

    public mutating func setBypassed(_ label: AudioChainLabel, _ bypassed: Bool) {
        instances[label]?.bypassed = bypassed
    }

    /// Removes an instance, except a stateful one in live playback, which is bypassed.
    @discardableResult
    public mutating func remove(_ label: AudioChainLabel, live: Bool) -> AudioChainRemoval {
        guard instances[label] != nil else { return .notPresent }
        if live, label.isStateful { instances[label]?.bypassed = true; return .bypassed }
        instances[label] = nil
        return .removed
    }

    /// The `af` value: the base graph as the existing producers compose it (`lavfi=[...]`, `lavfi=%N%...`, or
    /// empty), then the labelled instances in chain order.
    public func render(base: String) -> String { Self.render(base: base, instances: ordered) }

    public static func render(base: String, instances: [AudioChainInstance]) -> String {
        var parts: [String] = []
        if !base.isEmpty { parts.append(base) }
        let sorted = instances.sorted(by: { $0.label < $1.label })
        let firstStateful = sorted.firstIndex { $0.label.isStateful }
        for (index, instance) in sorted.enumerated() {
            if index == firstStateful { parts.append(formatPinEntry) }
            parts.append(entry(instance))
        }
        return parts.joined(separator: ",")
    }

    /// The format pin: an anonymous `lavfi` entry with `AudioEffectRecipes.formatPin`, written immediately before the first
    /// stateful instance in chain order, and only when one is rendered (a bypassed one counts: it keeps its place in the list). mpv
    /// re-creates a stateful filter when the audio format reaching it changes; a filter in front of the pin (the equalizer, a
    /// second base-graph filter, a `@dmx` or `@sur` that keeps the layout) may change the sample format, the pin converts to one fixed
    /// format, so the first stateful instance always receives the same sample format and keeps its history. It does not hide a change
    /// of sample rate or channel layout (this includes the real multichannel `@dmx` and `@sur` graphs). Only the first stateful
    /// instance sits behind the pin: a later one such as `@norm` receives what the meter before it outputs (packed double), so adding,
    /// removing or bypassing `@mi` in front of it restarts it.
    public static let formatPinEntry = "lavfi=[" + AudioEffectRecipes.formatPin + "]"

    /// `@label:[!]lavfi=<graph>`. A graph with `[` or `]` (pad labels, escaped brackets) would end mpv's bracket
    /// quoting early, so it is written with byte-length quoting `%N%`; the length counts UTF-8 bytes.
    public static func entry(_ instance: AudioChainInstance) -> String {
        let graph = instance.graph
        let quoted = graph.contains("[") || graph.contains("]") ? "%\(graph.utf8.count)%" + graph : "[" + graph + "]"
        return "@\(instance.label.rawValue):" + (instance.bypassed ? "!" : "") + "lavfi=" + quoted
    }
}

/// Escaping for text that becomes part of an ffmpeg filter graph (a file name in `amovie` or `sofalizer`).
public enum AudioFilterGraph {
    /// `value` as an option value inside a filter graph description. ffmpeg has two escaping levels
    /// (filter-option value, then graph description; ffmpeg-filters "Notes on filtergraph escaping"), and a
    /// value passes through both, so a backslash, a quote, a colon, a comma, a bracket, an equals sign or a
    /// semicolon in a path cannot end the option or the filter early. Spaces and non-ASCII need no escape.
    /// A value that may contain `=` must be passed with its key (`option(_:_:)`): without a key, ffmpeg reads
    /// `a=b` as the option `a`.
    public static func optionValue(_ value: String) -> String {
        var level1 = ""
        // Filter syntax applies to ASCII punctuation even if a combining mark follows it.
        for scalar in value.unicodeScalars {
            if scalar == "\\" || scalar == "'" || scalar == ":" { level1.append("\\") }
            level1.unicodeScalars.append(scalar)
        }
        var level2 = ""
        for scalar in level1.unicodeScalars {
            if "\\'[]=;,".unicodeScalars.contains(scalar) { level2.append("\\") }
            level2.unicodeScalars.append(scalar)
        }
        return level2
    }

    /// `key=<escaped value>`.
    public static func option(_ key: String, _ value: String) -> String { key + "=" + optionValue(value) }
}
