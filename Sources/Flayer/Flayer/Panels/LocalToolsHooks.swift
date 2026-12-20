import Foundation

/// What the preferences ask of the independent windows of the local tools.
enum LocalToolsHooks {
    /// Closes the windows of the tools that `p` no longer allows (语音对齐字幕, 智能列表, 检测片头片尾).
    @MainActor static func closeLocalTools(disabledIn p: FlayerPreferences) {
        FlayerUtilityWindows.closeLocalTools(disabledIn: p)
    }
}
