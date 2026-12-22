import Foundation
import Testing
@testable import Flayer

@MainActor @Suite struct PreferencesImportConsentTests {
    @Test func freshSettingsAreAllOptOut() {
        let p = FlayerPreferences()
        #expect(p.vodFeatures == VodFeatureSelection())
        #expect(!p.vodEnabled && !p.cinemaEnabled)
        #expect(!p.componentUpdateWeeklyCheck && !p.cinema.autoRefreshOnOpen)
    }

    @Test func importsCannotGrantNetworkAccessAndExportsKeepDeviceChoicesLocal() throws {
        let dir = try ArtworkTestSupport.scratchFolder("prefs")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("portable.json")
        let store = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("preferences.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        store.value.componentUpdateWeeklyCheck = false
        store.value.cinema.autoRefreshOnOpen = false
        store.value.onlinePosterMatching = false
        store.value.appUpdateWeeklyCheck = false
        store.value.cinema.onlineEnrichment = false
        try Data(#"{"componentUpdateWeeklyCheck":true,"appUpdateWeeklyCheck":true,"onlinePosterMatching":true,"cinema":{"onlineEnrichment":true,"autoRefreshOnOpen":true,"defaultDisplayMode":"posterWall"}}"#.utf8).write(to: file)
        try store.importFile(file)
        #expect(!store.value.componentUpdateWeeklyCheck)
        #expect(!store.value.cinema.autoRefreshOnOpen)
        #expect(!store.value.onlinePosterMatching)
        #expect(!store.value.appUpdateWeeklyCheck)
        #expect(!store.value.cinema.onlineEnrichment)
        #expect(store.value.cinema.defaultDisplayMode == "posterWall")
        store.value.componentUpdateWeeklyCheck = true
        store.value.cinema.autoRefreshOnOpen = true
        store.value.onlinePosterMatching = true
        store.value.appUpdateWeeklyCheck = true
        store.value.cinema.onlineEnrichment = true
        let before = store.value
        try store.export(to: file)
        let raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(raw["componentUpdateWeeklyCheck"] == nil)
        try store.importFile(file)
        #expect(store.value == before)
        try Data(#"{"componentUpdateWeeklyCheck":false,"appUpdateWeeklyCheck":false,"onlinePosterMatching":false,"cinema":{"onlineEnrichment":false,"autoRefreshOnOpen":false}}"#.utf8).write(to: file)
        try store.importFile(file)
        #expect(!store.value.onlinePosterMatching && !store.value.appUpdateWeeklyCheck && !store.value.cinema.onlineEnrichment)
        #expect(store.value.componentUpdateWeeklyCheck && store.value.cinema.autoRefreshOnOpen)
    }
}
