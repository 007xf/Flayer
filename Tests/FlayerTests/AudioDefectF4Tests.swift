import AppKit
import Foundation
import Testing
@testable import Flayer

/// Defects of the audio review (lab/impl/audio-01 section 6), each shown on the real libmpv (silent: `ao=pcm`
/// into a scratch file or `ao=null`) before it was fixed. The slot label is the test's own: the open's background
/// command setup writes the label of the audio effects, and must not take part.
@Suite("Audio defect F4: stale slot snapshot", .serialized)
struct AudioDefectF4Tests {
    // MARK: F4 - the slot snapshot taken before an await goes stale

    /// `applyAudio` read the labelled slots, then awaited the native snapshot; a slot set in that gap
    /// was missing from the chain `applyAudio` wrote afterwards.
    @MainActor
    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func aSlotSetWhileApplyAudioIsInFlightSurvives() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "stereo.wav", layout: .stereo, seconds: 2, source: .pink)
        let harness = try AudioCoordinatorHarness(folder: folder)
        defer { harness.close() }
        let c = harness.coordinator
        do {
            try await c.open(.init(source: .url(input), autoplay: false, enginePreference: .mpv))
            let core = try #require(c.mpv)
            for round in 1...6 {
                var settings = c.advancedMedia.audio
                settings.bassDB = Double(round % 2 == 0 ? 3 : 4)
                let apply = Task { @MainActor in try await c.advancedMedia.applyAudio(settings) }
                await Task.yield()
                // What CommandMPVServices.setAudioFilter does, while applyAudio awaits the native snapshot.
                try await c.mutateAudioFilters { _, slots in
                    slots["99-test-slot"] = "volume=0.5"
                    return ((), true)
                }
                try await apply.value
                let graph = (try await core.propertyJSON("af")).items.compactMap { $0["params"]["graph"].text }.joined(separator: ",")
                #expect(graph.contains("volume=0.5"), "round \(round): the slot was lost; af graph = \(graph)")
                #expect(graph.contains("bass=g=\(Int(settings.bassDB))"), "round \(round): the bass edit was lost; af graph = \(graph)")
                try await c.mutateAudioFilters { _, slots in
                    slots["99-test-slot"] = nil
                    return ((), true)
                }
            }
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }
}
