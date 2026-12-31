import Foundation

/// The 影视 entry of the home screen, kept out of `HomeSidebar.swift`: which entries are listed, and which page an entry shows.
extension HomeOpenAction {
    /// The four entries that are always there. 影视 (`vod`) is not in `allCases`: it is listed only while the section is switched on
    /// (`entries(vodEnabled:)`), so no list of the entries that does not ask for it can reach it.
    static var allCases: [HomeOpenAction] { [.open, .url, .live, .nas] }

    /// The entries the sidebar and the compact top row list, in order: 影视 stands between 直播 and NAS 与媒体库 when it is on.
    static func entries(vodEnabled: Bool) -> [HomeOpenAction] { vodEnabled ? [.open, .url, .live, .vod, .nas] : allCases }

    /// The entries as the preferences have them now (`FlayerPreferences.vodEnabled`): the public build ships with the switch off.
    @MainActor static var shown: [HomeOpenAction] { entries(vodEnabled: FlayerPreferencesStore.shared.value.vodEnabled) }

    /// The page this entry shows, when it shows one: the sidebar marks it selected while that page is open.
    var page: HomePage? {
        switch self {
        case .nas: return .drives
        case .vod: return .vod
        case .live: return .live
        default: return nil
        }
    }
}
