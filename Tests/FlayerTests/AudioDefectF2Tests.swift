import AppKit
import Foundation
import Testing
@testable import Flayer

/// Regression tests verifying voice enhancement keeps multichannel layouts and adds no content shift on the
/// real libmpv.
@Suite("Audio defect F2: dialogue enhancer and the channel layout", .serialized)
struct AudioDefectF2Tests {
    // MARK: F2 - dialogue enhancer turned 5.1 into 3.0

    /// With the default `audio-channels` the output of the old voice fragment on 5.1 input was 3.0
    /// (FL FR FC): the surround and LFE channels were gone before the audio output.
    @Test(.enabled(if: AudioTestSupport.nativeAvailable), arguments: [AudioTestSupport.Layout.stereo, .surround51, .surround71])
    func voiceEnhancementKeepsTheChannelLayout(layout: AudioTestSupport.Layout) async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "multi.wav", layout: layout, seconds: 2, source: .pink)
        let fragment = try #require(FlayerMediaCommandService.audioFXFragment(["voice"]))
        let render = try await AudioTestSupport.renderPCM(input: input, folder: folder, af: PlaybackCoordinator.composeFilters("", extra: ["60-audio-fx": fragment]))
        #expect(render.failure == nil, "\(render.failure ?? "")")
        #expect(render.channels == layout.channels, "voice enhancement changed \(layout.rawValue) into \(render.channels) channels")
    }

    /// The default voice effect adds no content shift (the old `dialoguenhance` added 32 ms that mpv does not compensate).
    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func voiceEnhancementAddsNoContentShift() async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "onset.wav", layout: .stereo, seconds: 3, source: .toneAfter(seconds: 1))
        let plain = try await AudioTestSupport.renderPCM(input: input, folder: folder)
        let fragment = try #require(FlayerMediaCommandService.audioFXFragment(["voice"]))
        let voiced = try await AudioTestSupport.renderPCM(input: input, folder: folder, af: PlaybackCoordinator.composeFilters("", extra: ["60-audio-fx": fragment]))
        let reference = try #require(plain.onset()), shifted = try #require(voiced.onset())
        #expect(abs(shifted - reference) < 0.002, "content shifted by \((shifted - reference) * 1000) ms")
    }
}
