import Foundation
import Testing
@testable import Flayer

@MainActor @Suite struct EditionAdSkipDefaultTests {

    @Test func onlyExactFullStringHasAnEditionDefault() {
        #expect(vodEditionDefaults(infoDictionary: ["FlayerEdition":"full"]) == [.hlsEdits])
        let other: [[String:Any]?] = [nil, [:], ["FlayerEdition":"public"], ["FlayerEdition":"Full"], ["FlayerEdition":1]]
        for info in other { #expect(vodEditionDefaults(infoDictionary: info).isEmpty) }
    }

    @Test func unstampedPreferencesNeverGainAnythingFromTheMaster() throws {
        for initial in [FlayerPreferences(), try JSONDecoder().decode(FlayerPreferences.self, from: Data("{}".utf8))] {
            for master in [false, true] {
                var p = initial; p.vodEnabled = master
                #expect(VodFeature.allCases.allSatisfy { !p.allowsVod($0) && !p.featureOptedIn($0) })
            }
        }
    }

    @Test func defaultsAreRuntimeOnlyAndLocalChoicesSurviveImportsAndRestart() throws {
        let d = try ArtworkTestSupport.scratchFolder("edition")
        defer { try? FileManager.default.removeItem(at: d) }
        let url = d.appendingPathComponent("prefs.json"), export = d.appendingPathComponent("portable.json")
        func store(_ full: Bool) -> FlayerPreferencesStore {
            FlayerPreferencesStore(fileURL: url, mediaServerTokens: MemoryMediaServerTokenStore(),
                                   defaultVodFeatures: full ? [.hlsEdits] : [])
        }
        func object(_ file: URL) throws -> [String:Any] {
            try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String:Any])
        }
        let initialFiles: [String?] = [nil, "{}", #"{"vodFeatures":[]}"#]
        for initial in initialFiles {
            if let initial { try Data(initial.utf8).write(to: url) }
            let v = store(true).value
            #expect(v.featureOptedIn(.hlsEdits) && !v.allowsVod(.hlsEdits))
            if let initial { #expect(try Data(contentsOf: url) == Data(initial.utf8)) }
            else { #expect(!FileManager.default.fileExists(atPath: url.path)) }
        }
        let full = store(true)
        full.value.vodEnabled = true
        #expect(full.value.allowsVod(.hlsEdits))
        #expect(FlayerSettingsSearchScope(full.value).preferences.allowsVod(.hlsEdits))
        #expect(try object(url)["vodFeatures"] as? [String] == [])
        #expect(try object(url)["vodFeaturesDeclined"] == nil)
        let raw = store(false)
        #expect(!raw.value.allowsVod(.hlsEdits) && !FlayerSettingsSearchScope(raw.value).preferences.allowsVod(.hlsEdits))
        try full.setVodFeature(.hlsEdits, enabled: false)
        #expect(!store(true).value.allowsVod(.hlsEdits))
        #expect(!FlayerSettingsSearchScope(full.value).preferences.allowsVod(.hlsEdits))
        #expect(try object(url)["vodFeaturesDeclined"] as? [String] == ["hlsEdits"])
        try full.export(to: export)
        let portable = try object(export)
        #expect(portable["vodFeaturesDeclined"] == nil && portable["vodFeatures"] == nil)
        try Data(#"{"vodEnabled":true,"confirmQuitWhilePlaying":true,"vodFeatures":["hlsEdits"],"vodFeaturesDeclined":["autoNextEpisode"]}"#.utf8).write(to: export)
        try full.importFile(export)
        #expect(full.value.confirmQuitWhilePlaying)
        #expect(!full.value.featureOptedIn(.hlsEdits))
        #expect(try object(url)["vodFeaturesDeclined"] as? [String] == ["hlsEdits"])
        full.reset()
        #expect(full.value.featureOptedIn(.hlsEdits) && !full.value.allowsVod(.hlsEdits))
        #expect(try object(url)["vodFeaturesDeclined"] == nil)
        try full.importFile(export)
        #expect(full.value.featureOptedIn(.hlsEdits)) // stamp survives decoding/import; foreign keys ignored.
    }

    @Test func declinesUseASortedSetForEveryNonSupplyFeature() throws {
        let d = try ArtworkTestSupport.scratchFolder("edition-declines")
        defer { try? FileManager.default.removeItem(at: d) }
        let file = d.appendingPathComponent("prefs.json")
        let store = FlayerPreferencesStore(fileURL: file, mediaServerTokens: MemoryMediaServerTokenStore())
        let features: [VodFeature] = [.hlsEdits, .autoNextEpisode, .hlsEdits, .sourceImport]
        for f in features {
            try store.setVodFeature(f, enabled: false)
        }
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String:Any])
        #expect(json["vodFeaturesDeclined"] as? [String] == ["autoNextEpisode", "hlsEdits"])
        try store.setVodFeature(.hlsEdits, enabled: true)
        let next = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String:Any])
        #expect(next["vodFeaturesDeclined"] as? [String] == ["autoNextEpisode"])
    }

    @Test func handEditedConflictAndUnknownDeclinesKeepOtherFieldsAndOmitEmptyArray() throws {
        let d = try ArtworkTestSupport.scratchFolder("edition-normalization")
        defer { try? FileManager.default.removeItem(at: d) }
        let file = d.appendingPathComponent("prefs.json")
        try Data(#"{"resumePlayback":false,"vodEnabled":true,"vodFeatures":["hlsEdits"],"vodFeaturesDeclined":["hlsEdits"]}"#.utf8).write(to: file)
        let alternatives: [Set<VodFeature>] = [[], [.hlsEdits]]
        for defaults in alternatives {
            let v = FlayerPreferencesStore(fileURL: file, mediaServerTokens: MemoryMediaServerTokenStore(), defaultVodFeatures: defaults).value
            #expect(!v.resumePlayback && v.vodEnabled && !v.allowsVod(.hlsEdits))
        }
        for decline in [#"[]"#, #"["sourceImport","unrecognised"]"#] {
            let data = Data("{\"vodFeaturesDeclined\":\(decline),\"resumePlayback\":false}".utf8)
            let v = try JSONDecoder().decode(FlayerPreferences.self, from: data)
            #expect(!v.resumePlayback && v.vodFeaturesDeclined == nil)
            let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(v)) as? [String:Any])
            #expect(json["vodFeaturesDeclined"] == nil)
        }
    }

    @Test func explicitOffIsRecordedEvenWhenTheCurrentValueIsOff() throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: d) }
        let file = d.appendingPathComponent("prefs.json"), store = FlayerPreferencesStore(fileURL: file, mediaServerTokens: MemoryMediaServerTokenStore())
        try store.setVodFeature(.hlsEdits, enabled: false)
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String:Any])
        #expect(json["vodFeaturesDeclined"] as? [String] == ["hlsEdits"])
        try store.setVodFeature(.hlsEdits, enabled: true)
        let enabled = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String:Any])
        #expect(enabled["vodFeaturesDeclined"] == nil)
        #expect(FlayerPreferencesStore(fileURL: file, mediaServerTokens: MemoryMediaServerTokenStore()).value.featureOptedIn(.hlsEdits))
    }
    @Test func declineWinsOverAnExplicitOnInTheSameFile() throws {
        let prefs = try JSONDecoder().decode(FlayerPreferences.self, from: Data(#"{"vodEnabled":true,"vodFeatures":["hlsEdits"],"vodFeaturesDeclined":["hlsEdits"]}"#.utf8))
        #expect(prefs.vodEnabled && !prefs.featureOptedIn(.hlsEdits) && !prefs.allowsVod(.hlsEdits))
    }
}
