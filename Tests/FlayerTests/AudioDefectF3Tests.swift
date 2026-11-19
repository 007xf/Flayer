import AppKit
import Foundation
import Testing
@testable import Flayer

/// Defects of the audio review (lab/impl/audio-01 section 6), each shown on the real libmpv (silent: `ao=pcm`
/// into a scratch file or `ao=null`) before it was fixed.
@Suite("Audio defect F3: stored settings reach a new core", .serialized)
struct AudioDefectF3Tests {
    // MARK: F3 - stored audio settings never reach a new mpv core

    @MainActor
    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func storedAudioSettingsReachTheMPVCoreCreatedByTheFirstOpen() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "stereo.wav", layout: .stereo, seconds: 2, source: .pink)
        let harness = try AudioCoordinatorHarness(folder: folder)
        defer { harness.close() }
        let c = harness.coordinator
        // At launch the preferences store pushes the stored settings before any mpv core exists.
        var stored = FlayerAudioSettings()
        stored.equalizerEnabled = true; stored.equalizerGains[5] = 6; stored.normalize = true; stored.preservePitch = false
        c.setAudioSettings(stored)
        _ = await AudioTestSupport.wait { !c.hasPendingLegacyAdjustments }
        do {
            try await c.open(.init(source: .url(input), autoplay: false, enginePreference: .mpv))
            let core = try #require(c.mpv)
            let af = try await core.propertyString("af") ?? ""
            #expect(af.contains("equalizer") && af.contains("dynaudnorm"), "the stored EQ and normaliser never reached mpv; af = \(af)")
            #expect(try await core.propertyFlag("audio-pitch-correction") == false, "stored pitch setting never reached mpv")
            // The same hole opens when the core is replaced (engine switch): a fresh core starts with an empty chain.
            await c.shutdown()
            try await c.open(.init(source: .url(input), autoplay: false, enginePreference: .mpv))
            let second = try #require(c.mpv)
            #expect(second !== core)
            let again = try await second.propertyString("af") ?? ""
            #expect(again.contains("equalizer"), "the replacement core did not receive the stored settings; af = \(again)")
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }
}
