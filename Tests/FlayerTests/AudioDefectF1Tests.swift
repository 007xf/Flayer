import AppKit
import Foundation
import Testing
@testable import Flayer

/// Defects of the audio review (lab/impl/audio-01 section 6), each shown on the real libmpv (silent: `ao=pcm`
/// into a scratch file or `ao=null`) before it was fixed.
@Suite("Audio defects F1: a filter that does not exist", .serialized)
struct AudioDefectF1Tests {
    // MARK: F1 - a filter name that does not exist

    /// `acrystalizer` is not a filter (it is `crystalizer`): a graph that names it makes libmpv drop the
    /// whole audio stream ("Audio: no audio"), EQ and everything else included.
    @Test(.enabled(if: AudioTestSupport.nativeAvailable), arguments: ["crystalizer", "denoise", "reverb", "voice"])
    func everyAudioEffectFragmentIsAcceptedByTheRuntime(effect: String) async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "stereo.wav", layout: .stereo, seconds: 2, source: .pink)
        let fragment = try #require(FlayerMediaCommandService.audioFXFragment([effect]))
        let chain = PlaybackCoordinator.composeFilters("", extra: ["60-audio-fx": fragment])
        let render = try await AudioTestSupport.renderPCM(input: input, folder: folder, af: chain)
        #expect(render.failure == nil, "libmpv rejected \(chain): \(render.failure ?? "")")
        #expect(render.rms() > 0.001, "\(effect) must still produce audio on stereo input")
    }
}
