import AppKit
import Foundation
import Testing
@testable import Flayer

/// The ledger's sign convention against the code that writes `audio-delay` today, on a real libmpv with its silent
/// `null` output. Nothing is audible and no device is touched.
@MainActor
@Suite("Audio delay ledger against libmpv", .serialized)
struct AudioDelayLedgerMPVTests {
    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func theExistingWritePathAndTheLedgerAgreeOnTheSign() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "tone.wav", layout: .stereo, seconds: 20, source: .sine(440))
        let harness = try AudioCoordinatorHarness(folder: folder)
        defer { harness.close() }
        let c = harness.coordinator
        do {
            try await c.open(.init(source: .url(input), autoplay: true, enginePreference: .mpv))
            let core = try #require(c.mpv)
            try await Task.sleep(nanoseconds: 500_000_000)

            // What the stepper does today: the user's value goes in as is, and mpv reports it as is.
            c.setAudioDelay(0.25)
            #expect(await AudioTestSupport.wait { c.model.audioDelay == 0.25 })
            #expect(AudioDelayLedger(userDelay: 0.25).audioDelay == c.model.audioDelay)
            #expect(try await core.propertyDouble("audio-delay") == 0.25)

            // What the ledger writes with a device part and a filter part.
            let ledger = AudioDelayLedger(userDelay: 0.25, deviceOffset: -0.12, filterLatency: 0.03)
            try await core.setProperty("audio-delay", double: ledger.audioDelay)
            #expect(await AudioTestSupport.wait { abs(c.model.audioDelay - 0.10) < 1e-9 })
            // The user's part is recovered from what mpv reports.
            #expect(ledger.userDelay(fromMPV: c.model.audioDelay) == 0.25)

            // A step of the stepper (+0.05, the catalog's step) moves the user's part by exactly that.
            c.setAudioDelay(c.model.audioDelay + 0.05)
            #expect(await AudioTestSupport.wait { abs(c.model.audioDelay - 0.15) < 1e-9 })
            #expect(ledger.userDelay(fromMPV: c.model.audioDelay) == 0.30)
        } catch { await c.shutdown(); throw error }
        await c.shutdown()
    }
}
