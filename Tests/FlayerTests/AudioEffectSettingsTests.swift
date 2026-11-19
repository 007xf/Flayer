import Foundation
import Testing
@testable import Flayer

/// The persisted choices of the audio effects: tolerant decoding, round trips, the place in `FlayerPreferences`
/// and the one-time migration of the legacy 音量标准化 toggle.
@Suite("Audio effect settings")
struct AudioEffectSettingsTests {
    private func decode(_ json: String) throws -> AudioEffectSettings {
        try JSONDecoder().decode(AudioEffectSettings.self, from: Data(json.utf8))
    }

    @Test func defaultsAreSmartWithAutomaticLoudness() {
        let s = AudioEffectSettings()
        #expect(s.mode == .smart && s.loudness == .automatic && s.surround && !s.allowSystemSpatial && !s.loudnessMigrated)
        #expect(s.nightStrength == .medium && s.voiceStrength == .medium)
        #expect(s.custom.taste == .off && s.custom.night == .off && s.custom.voice == .off && s.custom.loudness == .off)
    }

    @Test func everyFieldSurvivesARoundTrip() throws {
        var s = AudioEffectSettings()
        s.mode = .custom; s.nightStrength = .strong; s.voiceStrength = .light; s.loudness = .precise
        s.surround = false; s.allowSystemSpatial = true; s.loudnessMigrated = true
        s.custom.taste = .cinema; s.custom.night = .medium; s.custom.voice = .strong; s.custom.loudness = .strong
        s.custom.surround = false; s.custom.deviceCorrection = false
        let back = try JSONDecoder().decode(AudioEffectSettings.self, from: JSONEncoder().encode(s))
        #expect(back == s)
    }

    @Test func anEmptyObjectDecodesToTheDefaults() throws {
        #expect(try decode("{}") == AudioEffectSettings())
        #expect(try decode(#"{"custom":{}}"#) == AudioEffectSettings())
    }

    @Test func aMissingFieldFallsBackAloneAndOthersKeepTheirValue() throws {
        let s = try decode(#"{"mode":"night","nightStrength":"strong"}"#)
        #expect(s.mode == .night && s.nightStrength == .strong)
        #expect(s.voiceStrength == .medium && s.loudness == .automatic && s.surround)
    }

    @Test func anUnknownRawValueFallsBackToTheDefaultOfThatFieldOnly() throws {
        let s = try decode(#"{"mode":"cinema-2030","loudness":"strong","custom":{"taste":"jazz","night":"light"},"surround":"yes"}"#)
        #expect(s.mode == .smart, "an unknown mode is the default")
        #expect(s.loudness == .strong)
        #expect(s.custom.taste == .off && s.custom.night == .light)
        #expect(s.surround, "a value of the wrong type is the default")
    }

    // MARK: FlayerPreferences

    private func encodedDefaults() throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(FlayerPreferences())) as? [String: Any])
    }

    @Test func anOldPreferencesFileWithoutTheFieldDecodesToDefaults() throws {
        var object = try encodedDefaults()
        #expect(object["audioEffects"] != nil, "the new field is encoded beside pictureEffects")
        #expect(object["pictureEffects"] != nil)
        object["audioEffects"] = nil
        var legacy = FlayerAudioSettings()
        legacy.normalize = true; legacy.equalizerEnabled = true
        object["audio"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy))
        let old = try JSONDecoder().decode(FlayerPreferences.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.audioEffects == AudioEffectSettings())
        #expect(old.audio.normalize && old.audio.equalizerEnabled, "the legacy settings are read untouched")
    }

    @Test func aGarbledFieldDoesNotLoseTheRestOfThePreferences() throws {
        var object = try encodedDefaults()
        object["audioEffects"] = "nonsense"
        object["lastVolume"] = 0.4
        let p = try JSONDecoder().decode(FlayerPreferences.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(p.audioEffects == AudioEffectSettings() && p.lastVolume == 0.4)
    }

    @Test func thePreferencesRoundTripKeepsTheAudioEffects() throws {
        var p = FlayerPreferences()
        p.audioEffects.mode = .voice; p.audioEffects.voiceStrength = .strong; p.audioEffects.loudness = .light
        p.audioEffects.custom.taste = .warm
        let back = try JSONDecoder().decode(FlayerPreferences.self, from: JSONEncoder().encode(p))
        #expect(back.audioEffects == p.audioEffects)
        #expect(back == p)
    }

    // MARK: Migration of the legacy toggle

    @Test func aLegacyNormalizeBecomesLightAndTheLegacyFlagIsCleared() {
        let result = AudioEffectSettings.migrateLegacyNormalize(legacyNormalize: true, settings: AudioEffectSettings())
        #expect(result.settings.loudness == .light && result.settings.loudnessMigrated && result.clearLegacyNormalize)
    }

    @Test func noLegacyNormalizeLeavesAutomaticAndStillMarksTheMigrationDone() {
        let result = AudioEffectSettings.migrateLegacyNormalize(legacyNormalize: false, settings: AudioEffectSettings())
        #expect(result.settings.loudness == .automatic && result.settings.loudnessMigrated && !result.clearLegacyNormalize)
    }

    @Test func theMigrationRunsOnce() {
        let first = AudioEffectSettings.migrateLegacyNormalize(legacyNormalize: true, settings: AudioEffectSettings())
        // The user then chooses 关闭 and, by an older build or by hand, the legacy flag is true again.
        var settings = first.settings
        settings.loudness = .off
        let second = AudioEffectSettings.migrateLegacyNormalize(legacyNormalize: true, settings: settings)
        #expect(second.settings == settings && !second.clearLegacyNormalize, "a second run changes nothing")
    }

    @Test func anExplicitChoiceIsNeverReplacedButTheLegacyFlagStillGoes() {
        var settings = AudioEffectSettings()
        settings.loudness = .strong
        let result = AudioEffectSettings.migrateLegacyNormalize(legacyNormalize: true, settings: settings)
        #expect(result.settings.loudness == .strong && result.clearLegacyNormalize && result.settings.loudnessMigrated)
    }

    @Test func theMigrationDoesNotTouchTheOtherSettings() {
        var settings = AudioEffectSettings()
        settings.mode = .night; settings.custom.taste = .warm
        let result = AudioEffectSettings.migrateLegacyNormalize(legacyNormalize: true, settings: settings)
        var expected = settings
        expected.loudness = .light; expected.loudnessMigrated = true
        #expect(result.settings == expected)
    }

    // MARK: Levels

    @Test func levelsAndStrengthsConvertBothWays() {
        for strength in AudioEffectStrength.allCases { #expect(AudioEffectLevel(strength).strength == strength) }
        #expect(AudioEffectLevel(nil) == .off && AudioEffectLevel.off.strength == nil)
    }

    @Test func titlesAreSourceStringsInChinese() {
        #expect(AudioEffectMode.allCases.map(\.title) == ["智能", "原声", "夜间", "人声", "自定义"])
        #expect(AudioEffectStrength.allCases.map(\.title) == ["轻", "中", "强"])
        #expect(AudioEffectLevel.allCases.map(\.title) == ["关", "轻", "中", "强"])
        #expect(AudioTasteEQ.allCases.map(\.title) == ["关闭", "低音加强", "明亮", "温暖", "影院"])
        #expect(AudioLoudnessChoice.allCases.map(\.title) == ["自动", "关闭", "轻", "强", "精确"])
    }
}
