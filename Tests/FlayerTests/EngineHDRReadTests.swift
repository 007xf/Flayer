import AppKit
import AVFoundation
import Testing
@testable import Flayer

@Suite("Engine E HDR eligibility")
@MainActor struct EngineHDRReadTests {
    @MainActor private final class Probe {
        var calls = 0
        var answer = true
        func read() -> Bool { calls += 1; return answer }
    }

    @Test func e04OpeningRoutingAndRefreshShareEligibilityUntilADisplayNotification() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("engine-e-hdr")
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await ArtworkTestSupport.makeVideo(at: folder.appendingPathComponent("晴空物语.mp4"),
                                                           seconds: 2, size: "160x120", codec: "libx264")
        // Register the real per-window observer without ever ordering a window onscreen.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 160, height: 120),
                              styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var config = PlaybackCoordinatorConfiguration(defaultEngine: .avfoundation, audioEnabled: false,
                                                      hardwareDecoding: false, persistHistory: false,
                                                      playbackRangeStorageURL: nil)
        config.mpvEDROutput = true // live ranking also consults the display
        config.similarFiles = .selected; config.autoReuseTranscripts = false
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        let c = PlaybackCoordinator(configuration: config,
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json"), persistHistory: false),
                                    library: library)
        let probe = Probe()
        c.readHDREligibility = { probe.read() }
        do {
            #expect(probe.calls == 0)
            try await c.open(.init(source: .url(movie), autoplay: false, enginePreference: .avfoundation))
            try #require(c.model.media != nil)
            _ = c.liveRankingOptions
            for _ in 0..<3 { c.refreshHDRPresentation() }
            #expect(probe.calls == 1, "open, routing, ranking and three refreshes must share one system read")
            #expect(c.hdrPresentation.display.systemEligible == probe.answer)

            let beforeMount = probe.calls
            window.contentView = c.videoView
            #expect(!window.isVisible && c.videoView.window === window)
            #expect(probe.calls == beforeMount, "attaching the view refreshes headroom without invalidating eligibility")

            let changes: [(Notification.Name, AnyObject?)] = [
                (AVPlayer.eligibleForHDRPlaybackDidChangeNotification, nil),
                (NSApplication.didChangeScreenParametersNotification, nil),
                (NSWindow.didChangeScreenNotification, window)
            ]
            for (name, object) in changes {
                let before = probe.calls
                probe.answer.toggle()
                NotificationCenter.default.post(name: name, object: object)
                // The notification selector delivers on the main actor. Wait for the real reader, not a timer.
                let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                while probe.calls == before && ContinuousClock.now < deadline {
                    try Task.checkCancellation(); await Task.yield()
                }
                #expect(probe.calls == before + 1, "\(name.rawValue) must cause one new read")
                #expect(c.hdrPresentation.display.systemEligible == probe.answer, "\(name.rawValue) must present the new answer")
                c.refreshHDRPresentation(); _ = c.liveRankingOptions
                #expect(probe.calls == before + 1, "\(name.rawValue) must keep that answer for further refreshes")
            }

            let beforeOverride = probe.calls
            let override = HDRDisplayCapability(potentialHeadroom: 9, currentHeadroom: 4, systemEligible: true)
            c.configuration.displayCapabilityOverride = override
            c.refreshHDRPresentation()
            #expect(c.hdrPresentation.display == override)
            #expect(probe.calls == beforeOverride, "an override bypasses the system reader")
            await c.shutdown(); library.close()
        } catch { await c.shutdown(); library.close(); throw error }
    }
}
