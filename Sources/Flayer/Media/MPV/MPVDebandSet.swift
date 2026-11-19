import Foundation

/// A named set of mpv's deband parameters. `standard` replaces mpv's own defaults (grain 32) for the manual
/// toggle: measured grain of 24 to 32 costs 1.2 to 1.9 dB of fidelity without a benefit. `strong` is for very
/// low-bitrate sources.
public struct MPVDebandSet: Equatable, Sendable {
    public let iterations: Int
    public let threshold: Int
    public let range: Int
    public let grain: Int

    public static let standard = MPVDebandSet(iterations: 1, threshold: 35, range: 16, grain: 5)
    public static let strong = MPVDebandSet(iterations: 2, threshold: 60, range: 20, grain: 6)

    /// The four integer options, written as text: mpv refuses a double for these integer options (the native
    /// transaction failed with it). `deband` itself is switched separately.
    public var mutations: [MPVPropertyMutation] {
        [.string("deband-iterations", String(iterations)), .string("deband-threshold", String(threshold)),
         .string("deband-range", String(range)), .string("deband-grain", String(grain))]
    }
}
