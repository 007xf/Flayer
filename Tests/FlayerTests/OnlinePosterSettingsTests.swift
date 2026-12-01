import CryptoKit
import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("Online poster settings", .serialized)
struct OnlinePosterSettingsTests {
    private struct Rig {
        let root: URL
        let library: MediaLibrary
        let store: ArtworkStore
    }

    private func rig() throws -> Rig {
        let root = try ArtworkTestSupport.scratchFolder("online-settings")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        return Rig(root: root, library: library, store: try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories))
    }

    private func finish(_ r: Rig) {
        r.store.close()
        r.library.close()
        try? FileManager.default.removeItem(at: r.root)
    }

    @Test func clearingDownloadedPostersKeepsTheOthers() throws {
        let r = try rig()
        defer { finish(r) }
        let picture = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(seed: 3))
        try r.store.store(picture, key: "online-one", source: .online, provider: "tmdb", providerID: "1")
        try r.store.store(picture, key: "online-locked", source: .online, provider: "bangumi", providerID: "2")
        try r.store.lockMatch(key: "online-locked", provider: "bangumi", providerID: "2")
        try r.store.store(picture, key: "drawn", source: .generated)
        #expect(r.store.clearOnlineArtwork() == 2)
        #expect(r.store.record(forKey: "online-one") == nil)
        #expect(r.store.record(forKey: "drawn")?.source == .generated)
        let locked = try #require(r.store.record(forKey: "online-locked"))
        #expect(locked.userLocked && locked.providerID == "2" && locked.fileName.isEmpty, "a chosen match is kept and fetched again")
        #expect(r.store.clearOnlineArtwork() == 1, "the chosen match keeps its record (without a picture), so it is counted again")
    }

    @Test func theSwitchIsOnByDefaultAndTheNoticeActionsWork() throws {
        let fresh = FlayerPreferences()
        #expect(fresh.onlinePosterMatching && !fresh.onlinePosterNoticeDismissed && !fresh.onlinePosterNoticeAcknowledged)
        // A preferences file from before this setting decodes with the defaults.
        let old = try JSONDecoder().decode(FlayerPreferences.self, from: Data(#"{"version":1,"persistHistory":false}"#.utf8))
        #expect(old.onlinePosterMatching && !old.onlinePosterNoticeDismissed && !old.onlinePosterNoticeAcknowledged && !old.persistHistory)
        // A v1 profile that dismissed the earlier played-videos-only notice does NOT count as acknowledging v2.
        let legacyDismissed = try JSONDecoder().decode(FlayerPreferences.self, from: Data(#"{"version":1,"onlinePosterNoticeDismissed":true}"#.utf8))
        #expect(legacyDismissed.onlinePosterNoticeDismissed && legacyDismissed.onlinePosterNoticeVersion == 0 && !legacyDismissed.onlinePosterNoticeAcknowledged)
        let legacyFile = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-prefs-legacy-" + UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: legacyFile) }
        try Data(#"{"version":1,"onlinePosterNoticeDismissed":true}"#.utf8).write(to: legacyFile)
        let legacyStore = FlayerPreferencesStore(fileURL: legacyFile)
        #expect(legacyStore.showsOnlinePosterNotice, "legacy v1 dismissal must still show the v2 notice")

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-prefs-" + UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = FlayerPreferencesStore(fileURL: file)
        #expect(store.showsOnlinePosterNotice)
        store.keepOnlinePosterMatching()
        #expect(store.value.onlinePosterMatching && store.value.onlinePosterNoticeDismissed && store.value.onlinePosterNoticeAcknowledged && !store.showsOnlinePosterNotice)
        let other = FlayerPreferencesStore(fileURL: file)
        #expect(other.value.onlinePosterNoticeDismissed && other.value.onlinePosterNoticeAcknowledged && other.value.onlinePosterMatching, "stored")
        other.value.onlinePosterNoticeVersion = 0
        other.value.onlinePosterNoticeDismissed = false
        other.turnOffOnlinePosterMatching()
        #expect(!other.value.onlinePosterMatching && other.value.onlinePosterNoticeDismissed && other.value.onlinePosterNoticeAcknowledged && !other.showsOnlinePosterNotice)
        let reloaded = FlayerPreferencesStore(fileURL: file)
        #expect(!reloaded.value.onlinePosterMatching && reloaded.value.onlinePosterNoticeDismissed && reloaded.value.onlinePosterNoticeAcknowledged)
        // Only the app's own store drives the process-wide switch; a store on a temporary file leaves it alone.
        #expect(OnlineArtworkSwitch.shared.isOn)
    }

    @Test func aStoredOffIsReadBeforeAnyStoreExists() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-prefs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(FlayerPreferencesStore.storedOnlinePosterMatching(at: file), "no file: default on")
        try Data("not json".utf8).write(to: file)
        #expect(FlayerPreferencesStore.storedOnlinePosterMatching(at: file), "unreadable: default on")
        var off = FlayerPreferences()
        off.onlinePosterMatching = false
        try JSONEncoder().encode(off).write(to: file)
        #expect(!FlayerPreferencesStore.storedOnlinePosterMatching(at: file))
        off.onlinePosterMatching = true
        try JSONEncoder().encode(off).write(to: file)
        #expect(FlayerPreferencesStore.storedOnlinePosterMatching(at: file))
    }

    @Test func theSettingsModelSavesAndRemovesTheKeyAndSaysSo() throws {
        let store = RecordingCredentials()
        let model = OnlinePosterSettingsModel(keys: .fake(store: store))
        #expect(!model.tmdbInUse)
        model.save("not a key")
        #expect(store.writes == 0 && model.message != nil && !model.hasSavedKey)
        model.save(OnlineFixtures.key)
        #expect(store.writes == 1 && model.hasSavedKey && model.tmdbInUse && model.message?.contains(OnlineFixtures.key) == false)
        model.remove()
        #expect(!model.hasSavedKey && !model.tmdbInUse)
        let builtIn = OnlinePosterSettingsModel(keys: .fake(builtIn: OnlineFixtures.otherKey))
        #expect(builtIn.hasBuiltInKey && builtIn.tmdbInUse && !builtIn.hasSavedKey)
        let isolated = OnlinePosterSettingsModel(keys: .fake(saved: OnlineFixtures.key, builtIn: OnlineFixtures.otherKey, isolated: true))
        #expect(!isolated.tmdbInUse)
    }

    @Test func theTMDBLogoIsInTheResourcesUnmodifiedWithItsNotice() throws {
        let logo = try #require(FlayerResources.bundle.url(forResource: "TMDB-logo-blue-short", withExtension: "svg", subdirectory: "Resources/Attribution")
                                ?? FlayerResources.bundle.url(forResource: "TMDB-logo-blue-short", withExtension: "svg"))
        let digest = SHA256.hash(data: try Data(contentsOf: logo)).map { String(format: "%02x", $0) }.joined()
        #expect(digest == "8e7b30f73a4020692ccca9c88bafe5dcb6f8a62a4c6bc55cd9ba82bb2cd95f6c", "the file TMDB published, byte for byte")
        let notice = try #require(FlayerResources.bundle.url(forResource: "TMDB-logo-NOTICE", withExtension: "txt", subdirectory: "Resources/Attribution")
                                  ?? FlayerResources.bundle.url(forResource: "TMDB-logo-NOTICE", withExtension: "txt"))
        let text = try String(contentsOf: notice, encoding: .utf8)
        #expect(text.contains("trademark") && text.contains("not covered by the licence"))
        #expect(OnlinePosterMatchingSection.tmdbNotice == "This application uses TMDB and the TMDB APIs but is not endorsed, certified, or otherwise approved by TMDB.")
        #expect(OnlinePosterMatchingSection.tvmazeLine == "TV metadata and images from TVmaze.com (CC BY-SA)" && OnlinePosterMatchingSection.bangumiLine == "Anime data from Bangumi (bgm.tv)")
    }
}
