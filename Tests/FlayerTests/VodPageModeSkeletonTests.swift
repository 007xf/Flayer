import Foundation
import Testing
@testable import Flayer

/// The skeleton of the 影视 page's mode control (vod-page 1): which modes exist, and what the page falls back to.
@MainActor
@Suite("Vod page modes")
struct VodPageModeSkeletonTests {
    private func preferences(_ configure: (inout FlayerPreferences) -> Void = { _ in }) -> FlayerPreferences {
        var p = FlayerPreferences()
        p.vodEnabled = true
        configure(&p)
        return p
    }

    @Test func withEveryOptionalSwitchOffOnlySearchExistsAndNoControlIsDrawn() {
        let availability = VodPageAvailability(preferences())
        let modes = VodPageRules.modes(availability)
        #expect(modes == [.search])
        #expect(!VodPageRules.showsModePicker(modes))
        #expect(availability == VodPageAvailability())
    }

    @Test func eachSwitchAddsItsOwnSegmentInTheFixedOrder() throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-page-modes")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        store.value.vodEnabled = true
        let order: [(VodFeature, VodPageMode)] = [(.categoryBrowse, .browse), (.seriesSubscriptions, .follow), (.creatorSubscriptions, .creators)]
        var expected: [VodPageMode] = [.search]
        for (feature, mode) in order {
            try store.setVodFeature(feature, enabled: true)
            expected.append(mode)
            #expect(VodPageRules.modes(VodPageAvailability(store.value)) == expected)
        }
        #expect(VodPageRules.showsModePicker(expected))
    }

    @Test func aModeWhoseSwitchIsOffFallsBackToSearch() {
        let none: [VodPageMode] = [.search]
        for mode in VodPageMode.allCases { #expect(VodPageRules.effectiveMode(stored: mode, available: none) == .search, "\(mode)") }
        let some: [VodPageMode] = [.search, .follow]
        #expect(VodPageRules.effectiveMode(stored: .follow, available: some) == .follow)
        #expect(VodPageRules.effectiveMode(stored: .browse, available: some) == .search)
        #expect(VodPageRules.effectiveMode(stored: .creators, available: some) == .search)
    }

    @Test func theMasterSwitchOffRemovesEveryOptionalMode() throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-page-modes")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        store.value.vodEnabled = true
        try store.setVodFeature(.categoryBrowse, enabled: true)
        try store.setVodFeature(.seriesSubscriptions, enabled: true)
        store.value.vodEnabled = false
        #expect(VodPageRules.modes(VodPageAvailability(store.value)) == [.search])
    }

    @Test func theSegmentsHaveTheirOwnTitlesAndTheStoredModeStartsOnSearch() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(VodPageMode.allCases.map { VodModeWords.title($0, charts: true) } == ["热门", "分类", "追更", "创作者"])  // l10n-ignore
            #expect(VodModeWords.title(.search, charts: false) == "搜索")  // l10n-ignore
        }
        #expect(FlayerUIState().vodPageMode == .search)
        VodPageActions().selectMode(.follow)   // the default does nothing
    }
}
