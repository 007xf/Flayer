import Foundation
import Testing
@testable import Flayer

@MainActor @Suite struct FlayerHoldArrowPreferencesTests {
    @Test(arguments: [
        #"{"version":1,"seekStepShort":12}"#,
        #"{"version":1,"seekStepShort":12,"holdArrowScrub":null}"#,
        #"{"version":1,"seekStepShort":12,"holdArrowScrub":"invalid"}"#,
    ])
    func holdArrowScrubDefaultsForOlderAndMalformedPreferences(_ json: String) throws {
        #expect(FlayerPreferences().holdArrowScrub)
        let preferences = try JSONDecoder().decode(FlayerPreferences.self, from: Data(json.utf8))
        #expect(preferences.holdArrowScrub)
        #expect(preferences.seekStepShort == 12)
    }

    @Test(arguments: [false, true])
    func holdArrowScrubSurvivesExportImportAndReload(_ enabled: Bool) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Flayer-HoldArrowPreferences-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceURL = root.appendingPathComponent("source.json")
        let targetURL = root.appendingPathComponent("target.json")
        let exportURL = root.appendingPathComponent("export.json")
        let source = FlayerPreferencesStore(fileURL: sourceURL, mediaServerTokens: MemoryMediaServerTokenStore())
        let target = FlayerPreferencesStore(fileURL: targetURL, mediaServerTokens: MemoryMediaServerTokenStore())
        source.value.holdArrowScrub = enabled
        target.value.holdArrowScrub = !enabled

        try source.export(to: exportURL)
        let exported = try JSONSerialization.jsonObject(with: Data(contentsOf: exportURL)) as? [String: Any]
        #expect(exported?["holdArrowScrub"] as? Bool == enabled)
        try target.importFile(exportURL)

        #expect(target.value.holdArrowScrub == enabled)
        let reloaded = FlayerPreferencesStore(fileURL: targetURL, mediaServerTokens: MemoryMediaServerTokenStore())
        #expect(reloaded.value.holdArrowScrub == enabled)
    }
}
