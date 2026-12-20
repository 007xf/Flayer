import Foundation
import Testing
@testable import Flayer

@Suite("Hand-off preferences")
@MainActor
struct HandoffPreferencesTests {
    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-handoff-prefs-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func theDefaultsAreAutomaticAndAsking() {
        let defaults = FlayerPreferences()
        #expect(defaults.handoffMode == .automatic)
        #expect(defaults.handoffApplicationBundleID == nil)
        #expect(!defaults.handoffSkipConfirmation)
        #expect(defaults.handoffLocalWatchFolder == nil)
        #expect(defaults.handoffCloudWatchFolder == nil)
    }

    @Test func theFieldsRoundTripThroughTheFile() throws {
        let folder = try scratch(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("preferences.json")
        let writer = FlayerPreferencesStore(fileURL: file)
        writer.value.handoffMode = .local
        writer.value.handoffApplicationBundleID = "org.example.client"
        writer.value.handoffSkipConfirmation = true
        writer.value.handoffLocalWatchFolder = "/Fixture/Downloads"
        writer.value.handoffCloudWatchFolder = HandoffCloudFolder(driveID: "fixture-drive", url: "fixture-drive://root/downloads", itemID: "f1")
        let reader = FlayerPreferencesStore(fileURL: file)
        #expect(reader.value.handoffMode == .local)
        #expect(reader.value.handoffApplicationBundleID == "org.example.client")
        #expect(reader.value.handoffSkipConfirmation)
        #expect(reader.value.handoffLocalWatchFolder == "/Fixture/Downloads")
        #expect(reader.value.handoffCloudWatchFolder == writer.value.handoffCloudWatchFolder)
        #expect(reader.value.handoffCloudWatchFolder?.folder?.source == .remote(driveID: "fixture-drive"))
        #expect(reader.value == writer.value)
    }

    @Test func anOldFileWithoutTheKeysStillLoads() throws {
        let folder = try scratch(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("preferences.json")
        try Data(#"{"version":1,"persistHistory":false,"autoplay":false,"remoteCacheEnabled":false}"#.utf8).write(to: file)
        let store = FlayerPreferencesStore(fileURL: file)
        #expect(!store.value.persistHistory && !store.value.autoplay && !store.value.remoteCacheEnabled, "what the file had is kept")
        #expect(store.value.handoffMode == .automatic)
        #expect(store.value.handoffApplicationBundleID == nil)
        #expect(!store.value.handoffSkipConfirmation)
        #expect(store.value.handoffLocalWatchFolder == nil)
        #expect(store.value.handoffCloudWatchFolder == nil)
    }

    @Test func unreadableValuesFallBackToTheDefaults() throws {
        let folder = try scratch(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("preferences.json")
        try Data(#"{"handoffMode":"somethingNew","handoffSkipConfirmation":"yes","handoffCloudWatchFolder":{"driveID":5},"handoffLocalWatchFolder":"/Fixture/Downloads"}"#.utf8).write(to: file)
        let store = FlayerPreferencesStore(fileURL: file)
        #expect(store.value.handoffMode == .automatic)
        #expect(!store.value.handoffSkipConfirmation)
        #expect(store.value.handoffCloudWatchFolder == nil)
        #expect(store.value.handoffLocalWatchFolder == "/Fixture/Downloads", "one bad value does not take the others with it")
    }

    @Test func aFileWrittenByThisVersionStillLoadsWithoutTheNewKeysInAnOlderReader() throws {
        // The new keys are additive: an older reader ignores unknown keys, which is what keeps 0.6.2 able to open the file.
        let folder = try scratch(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("preferences.json")
        let store = FlayerPreferencesStore(fileURL: file)
        store.value.handoffSkipConfirmation = true
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(object["handoffSkipConfirmation"] as? Bool == true)
        #expect(object["version"] as? Int == FlayerPreferences.currentVersion, "no version bump")
    }
}
