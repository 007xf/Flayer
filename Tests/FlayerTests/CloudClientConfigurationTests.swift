import Foundation
import Testing
@testable import Flayer

@Suite("Cloud client configuration", .serialized)
struct CloudClientConfigurationTests {
    @Test func theBundleWinsAndThePreferencesFillTheGaps() {
        var developer = CloudDeveloperSettings()
        developer.oneDriveClientID = "dev-onedrive"; developer.googleClientID = "dev-google"; developer.googleClientSecret = "dev-secret"
        let bundle: [String: Any] = ["FlayerOneDriveClientID": "bundle-onedrive"]
        let mixed = CloudClientConfiguration(infoDictionary: bundle, developer: developer)
        #expect(mixed.oneDriveClientID == "bundle-onedrive")
        #expect(mixed.googleClientID == "dev-google" && mixed.googleClientSecret == "dev-secret")

        let google: [String: Any] = ["FlayerGoogleClientID": "bundle-google"]
        let withoutSecret = CloudClientConfiguration(infoDictionary: google, developer: developer)
        #expect(withoutSecret.googleClientID == "bundle-google" && withoutSecret.googleClientSecret == nil, "The secret never comes from another source than the identifier")
        let both = CloudClientConfiguration(infoDictionary: google.merging(["FlayerGoogleClientSecret": "bundle-secret"]) { $1 }, developer: developer)
        #expect(both.googleClientSecret == "bundle-secret")
    }

    @Test func nothingConfiguredMeansNoServiceAndBlanksCountAsNothing() {
        let none = CloudClientConfiguration(infoDictionary: nil, developer: CloudDeveloperSettings())
        #expect(none.configuredServices.isEmpty && !none.isConfigured(.oneDrive) && !none.isConfigured(.googleDrive))
        let blanks: [String: Any] = ["FlayerOneDriveClientID": "  ", "FlayerGoogleClientID": "$(FLAYER_GOOGLE_CLIENT_ID)", "FlayerGoogleClientSecret": "x"]
        let config = CloudClientConfiguration(infoDictionary: blanks, developer: CloudDeveloperSettings())
        #expect(config.configuredServices.isEmpty && config.googleClientSecret == nil)
        let one = CloudClientConfiguration(oneDriveClientID: " abc ")
        #expect(one.configuredServices == [.oneDrive] && one.oneDriveClientID == "abc")
        #expect(!"\(one)".contains("abc"))
        #expect(CloudClientConfiguration.current(developer: CloudDeveloperSettings(), bundle: Bundle(for: Probe.self)).configuredServices.isEmpty)
    }

    private final class Probe {}

    @Test func anOldPreferencesFileLoadsWithEmptyDeveloperFields() throws {
        let old = Data(#"{"version":1,"resumePlayback":false,"autoplay":false}"#.utf8)
        let preferences = try JSONDecoder().decode(FlayerPreferences.self, from: old)
        #expect(preferences.cloudDeveloper.isEmpty && preferences.resumePlayback == false && preferences.autoplay == false)
        let wrongType = Data(#"{"resumePlayback":false,"cloudDeveloper":"nonsense"}"#.utf8)
        let tolerant = try JSONDecoder().decode(FlayerPreferences.self, from: wrongType)
        #expect(tolerant.cloudDeveloper.isEmpty && tolerant.resumePlayback == false)
        let oneBad = Data(#"{"cloudDeveloper":{"oneDriveClientID":5,"googleClientID":"g-id"}}"#.utf8)
        let partial = try JSONDecoder().decode(FlayerPreferences.self, from: oneBad)
        #expect(partial.cloudDeveloper.googleClientID == "g-id" && partial.cloudDeveloper.oneDriveClientID.isEmpty)
    }

    @Test func theDeveloperFieldsRoundTripAndStayOnThisMac() throws {
        var preferences = FlayerPreferences()
        preferences.cloudDeveloper.oneDriveClientID = "dev-onedrive"
        let legacy = try JSONDecoder().decode(CloudDeveloperSettings.self,
                         from: Data(#"{"googleClientSecret":"legacy-fixture-value"}"#.utf8))
        #expect(legacy.googleClientSecret == "legacy-fixture-value")
        #expect(!(String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self)).contains("legacy-fixture-value"))
        let data = try JSONEncoder().encode(preferences)
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: data)
        #expect(decoded.cloudDeveloper == preferences.cloudDeveloper && decoded == preferences)
        #expect(Set(FlayerPreferences.deviceLocalCloudKeys) == ["cloudDeveloper", "cloudAccounts"])
    }

    @MainActor
    @Test func exportLeavesTheFieldsOutAndImportKeepsTheCurrentOnes() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-cloud-prefs-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FlayerPreferencesStore(fileURL: directory.appendingPathComponent("preferences.json"))
        store.value.cloudDeveloper.oneDriveClientID = "dev-onedrive"
        let local = CloudAccountReference(service: .oneDrive, key: CloudRandom.accountKey())
        let other = CloudAccountReference(service: .googleDrive, key: CloudRandom.accountKey())
        try store.setCloudAccounts([local])
        let exported = directory.appendingPathComponent("export.json")
        try store.export(to: exported)
        let export = try String(contentsOf: exported, encoding: .utf8)
        let object = try #require(JSONSerialization.jsonObject(with: Data(export.utf8)) as? [String: Any])
        #expect(object["cloudDeveloper"] == nil && object["cloudAccounts"] == nil)
        #expect(!export.contains("dev-onedrive") && !export.contains(local.key))

        var foreign = FlayerPreferences()
        foreign.cloudDeveloper.oneDriveClientID = "someone-elses"
        let file = directory.appendingPathComponent("foreign.json")
        var foreignJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(foreign)) as? [String: Any])
        foreignJSON["cloudAccounts"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([other]))
        try JSONSerialization.data(withJSONObject: foreignJSON).write(to: file)
        try store.importFile(file)
        #expect(store.value.cloudDeveloper.oneDriveClientID == "dev-onedrive" && store.value.cloudAccounts == [local])
    }
}
