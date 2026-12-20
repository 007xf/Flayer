import Foundation

/// The catalog commands behind the A-B loop controls (the A key, the inspector chips). Going through the catalog also drops the loop
/// a toggle command had put aside.
enum ABLoopCommands {
    static let markA = FlayerCommandID(rawValue: "flayer.menu.101_0_9_10_0")
    static let markB = FlayerCommandID(rawValue: "flayer.menu.101_0_9_10_5")
    static let clear = FlayerCommandID(rawValue: "flayer.ab.clear")
}

/// The catalog command that turns the subtitles off and remembers the choice.
enum SubtitleCommands {
    static let off = FlayerCommandID(rawValue: "flayer.subtitle.off")
}
