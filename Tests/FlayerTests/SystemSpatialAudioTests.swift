import AVFoundation
import Foundation
import Testing
@testable import Flayer

/// The switch 允许系统空间音频: the mapping to `allowedAudioSpatializationFormats`, its application to real `AVPlayerItem`s (read back from the
/// item; nothing is played), and its wiring through the engine and the coordinator. The tests make no claim about what the system does with the value:
/// the application cannot know.
@MainActor
@Suite("System spatial audio switch")
struct SystemSpatialAudioTests {
    private func makeItem() throws -> (item: AVPlayerItem, folder: URL) {
        let folder = try AudioTestSupport.makeFolder("spatial")
        // An item over a file that need not exist: only the property is read; nothing is loaded or played.
        let item = AVPlayerItem(asset: AVURLAsset(url: folder.appendingPathComponent("none.mov")))
        return (item, folder)
    }

    @Test func onMapsToStereoAndMultichannelAndOffSetsNothing() {
        #expect(SystemSpatialAudio.formatsForNewItem(allowed: true) == .monoStereoAndMultichannel)
        #expect(SystemSpatialAudio.formatsForNewItem(allowed: false) == nil, "off leaves the platform default alone")
    }

    @Test func theValuesAreTheDocumentedBitMasks() {
        // AVAudioSpatializationFormats: monoAndStereo 0x3, multichannel 0x4, all 0x7 (AVAudioProcessingSettings.h).
        #expect(AVAudioSpatializationFormats.monoAndStereo.rawValue == 0x3 && AVAudioSpatializationFormats.multichannel.rawValue == 0x4)
        #expect(AVAudioSpatializationFormats.monoStereoAndMultichannel.rawValue == 0x7)
        #expect(SystemSpatialAudio.formatsForNewItem(allowed: true)?.contains(.monoAndStereo) == true)
        #expect(SystemSpatialAudio.formatsForNewItem(allowed: true)?.contains(.multichannel) == true)
    }

    @Test func anItemThatExistsWhenTheSwitchChangesGetsTheExplicitValueOrTheDocumentedDefault() {
        #expect(SystemSpatialAudio.formatsForExistingItem(allowed: true, hasVideo: true) == .monoStereoAndMultichannel)
        #expect(SystemSpatialAudio.formatsForExistingItem(allowed: true, hasVideo: false) == .monoStereoAndMultichannel)
        #expect(SystemSpatialAudio.formatsForExistingItem(allowed: false, hasVideo: true) == .monoStereoAndMultichannel, "default with video")
        #expect(SystemSpatialAudio.formatsForExistingItem(allowed: false, hasVideo: false) == .multichannel, "default for audio only")
    }

    @Test func configureSetsTheItemWhenOnAndLeavesItWhenOff() throws {
        let (item, folder) = try makeItem(); defer { try? FileManager.default.removeItem(at: folder) }
        let untouched = item.allowedAudioSpatializationFormats
        SystemSpatialAudio.configure(item, allowed: false)
        #expect(item.allowedAudioSpatializationFormats == untouched, "off: whatever the platform gave stays")
        SystemSpatialAudio.configure(item, allowed: true)
        #expect(item.allowedAudioSpatializationFormats == .monoStereoAndMultichannel)
    }

    @Test func updateMovesAnExistingItemBothWays() throws {
        let (item, folder) = try makeItem(); defer { try? FileManager.default.removeItem(at: folder) }
        SystemSpatialAudio.update(item, allowed: true, hasVideo: false)
        #expect(item.allowedAudioSpatializationFormats == .monoStereoAndMultichannel)
        SystemSpatialAudio.update(item, allowed: false, hasVideo: false)
        #expect(item.allowedAudioSpatializationFormats == .multichannel)
        SystemSpatialAudio.update(item, allowed: false, hasVideo: true)
        #expect(item.allowedAudioSpatializationFormats == .monoStereoAndMultichannel)
    }

    @Test func theEngineStartsOffAndFollowsTheCoordinatorsSwitch() throws {
        let folder = try AudioTestSupport.makeFolder("spatial"); defer { try? FileManager.default.removeItem(at: folder) }
        let harness = try AudioCoordinatorHarness(folder: folder); defer { harness.close() }
        let c = harness.coordinator
        #expect(!c.avEngine.allowSystemSpatialAudio, "default off")
        c.setSystemSpatialAudio(true)
        #expect(c.avEngine.allowSystemSpatialAudio)
        // The loaded item moves with the switch.
        let item = AVPlayerItem(asset: AVURLAsset(url: folder.appendingPathComponent("none.mov")))
        c.avEngine.player.replaceCurrentItem(with: item)
        c.setSystemSpatialAudio(false)
        #expect(!c.avEngine.allowSystemSpatialAudio)
        #expect(item.allowedAudioSpatializationFormats == .monoStereoAndMultichannel || item.allowedAudioSpatializationFormats == .multichannel)
        c.setSystemSpatialAudio(true)
        #expect(item.allowedAudioSpatializationFormats == .monoStereoAndMultichannel)
        c.avEngine.player.replaceCurrentItem(with: nil)
    }

    @Test func theSettingIsOffByDefaultAndSurvivesAnOldPreferencesFile() throws {
        #expect(AudioEffectSettings().allowSystemSpatial == false)
        let old = try JSONDecoder().decode(AudioEffectSettings.self, from: Data(#"{"mode":"night"}"#.utf8))
        #expect(old.allowSystemSpatial == false && old.mode == .night)
        var on = AudioEffectSettings(); on.allowSystemSpatial = true
        let round = try JSONDecoder().decode(AudioEffectSettings.self, from: JSONEncoder().encode(on))
        #expect(round.allowSystemSpatial)
    }
}
