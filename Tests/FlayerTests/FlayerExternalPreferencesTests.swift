import Foundation
import Testing
@testable import Flayer

@MainActor
struct FlayerExternalPreferencesTests {
    @Test func oldPreferencesEnableWeeklyChecksWithNoTrustOrUpdateHistory() throws {
        let preferences = try JSONDecoder().decode(
            FlayerPreferences.self, from: Data(#"{"version":1,"autoplay":false}"#.utf8)
        )
        #expect(!preferences.autoplay)
        #expect(preferences.rememberedLinkHosts.isEmpty)
        #expect(preferences.appUpdateWeeklyCheck)
        #expect(preferences.appUpdateLastCheck == nil)
        #expect(preferences.appUpdateLastAnnouncedVersion == nil)
    }

    @Test func rememberedHostsAreNormalizedPersistedAndCleared() throws {
        try withStore(#"{"rememberedLinkHosts":["Z.example","A.example","z.EXAMPLE",""]}"#) { store, file in
            #expect(store.value.rememberedLinkHosts == ["a.example", "z.example"])

            store.rememberLinkHost("M.example")
            store.rememberLinkHost("a.EXAMPLE")
            let saved = try JSONDecoder().decode(FlayerPreferences.self, from: Data(contentsOf: file))
            #expect(saved.rememberedLinkHosts == ["a.example", "m.example", "z.example"])

            store.clearRememberedLinkHosts()
            let cleared = try JSONDecoder().decode(FlayerPreferences.self, from: Data(contentsOf: file))
            #expect(store.value.rememberedLinkHosts.isEmpty)
            #expect(cleared.rememberedLinkHosts.isEmpty)
        }
    }

    @Test func settingsTransferKeepsExternalTrustAndUpdateHistoryLocal() throws {
        try withStore("{}") { store, file in
            let incoming = file.deletingLastPathComponent().appendingPathComponent("import.json")
            let foreign = #"{"rememberedLinkHosts":["foreign.example"],"appUpdateLastCheck":999,"appUpdateLastAnnouncedVersion":"9.0","appUpdateWeeklyCheck":false}"#
            try Data(foreign.utf8).write(to: incoming)
            try store.importFile(incoming)
            #expect(store.value.rememberedLinkHosts.isEmpty)
            #expect(store.value.appUpdateLastCheck == nil)
            #expect(store.value.appUpdateLastAnnouncedVersion == nil)
            #expect(!store.value.appUpdateWeeklyCheck)

            let checked = Date(timeIntervalSinceReferenceDate: 100)
            store.rememberLinkHost("local.example")
            store.value.appUpdateLastCheck = checked
            store.value.appUpdateLastAnnouncedVersion = "1.2.3"
            try store.importFile(incoming)
            #expect(store.value.rememberedLinkHosts == ["local.example"])
            #expect(store.value.appUpdateLastCheck == checked)
            #expect(store.value.appUpdateLastAnnouncedVersion == "1.2.3")

            let outgoing = file.deletingLastPathComponent().appendingPathComponent("export.json")
            try store.export(to: outgoing)
            let exported = try JSONDecoder().decode(FlayerPreferences.self, from: Data(contentsOf: outgoing))
            #expect(exported.rememberedLinkHosts.isEmpty)
            #expect(exported.appUpdateLastCheck == nil)
            #expect(exported.appUpdateLastAnnouncedVersion == nil)
            #expect(!exported.appUpdateWeeklyCheck)

            store.reset()
            #expect(store.value.rememberedLinkHosts.isEmpty)
            #expect(store.value.appUpdateWeeklyCheck)
            #expect(store.value.appUpdateLastCheck == checked)
            #expect(store.value.appUpdateLastAnnouncedVersion == "1.2.3")
        }
    }

    private func withStore(_ json: String, _ test: (FlayerPreferencesStore, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Flayer-ExternalPreferences-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let file = root.appendingPathComponent("preferences.json")
        try Data(json.utf8).write(to: file)
        let store = FlayerPreferencesStore(fileURL: file, mediaServerTokens: MemoryMediaServerTokenStore([:]),
                                           endMediaServerSession: { _, _, _ in })
        try test(store, file)
    }
}
