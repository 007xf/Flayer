import Foundation

/// The four 影视 features that the one button 开启推荐功能 turns on together. The settings page and the offer on the 影视 page read
/// this one list, so they cannot disagree on what "all on" means. The ad-skipping rules are not part of it, and nothing here adds a
/// source or turns off what the user already has on.
enum VodRecommendedSet {
    static let features: [VodFeature] = [.streamSearch, .sourceExplanations, .skipPoints, .seriesRate]

    /// All four are on (the saved choices, not the effective ones).
    static func isFullyOn(_ p: FlayerPreferences) -> Bool { features.allSatisfy { p.featureOptedIn($0) } }

    /// None of the four has ever been turned on: the offer on the 影视 page is made only then.
    static func isUntouched(_ p: FlayerPreferences) -> Bool { features.allSatisfy { !p.featureOptedIn($0) } }

    /// Turns the four on with the back end's one-shot preset (D3): one durable write, the master switch is not touched (a disabled master
    /// throws `VodSupplyError.disabled`), no source is added and nothing the user has on is turned off. The back end's own list and
    /// `features` must stay the same four; a test pins it.
    @MainActor static func apply(to store: FlayerPreferencesStore) throws { try store.applyVodPreset(.recommended) }

    /// The offer on the 影视 page: its text, the help behind it and the line that replaces it when the write failed.
    static var promptText: String { FL("可以一键开启常用的影视功能。") }
    static var promptHelp: String { FL("包括先到先显示搜索结果、显示选线理由、按剧跳过片头片尾和按剧记住倍速。") }
    static var failureText: String { FL("无法开启推荐功能，请重试。") }
}
