import AppKit
import Foundation
import Testing
@testable import Flayer

/// Defects of the audio review (lab/impl/audio-01 section 6), each shown on the real libmpv (silent: `ao=pcm`
/// into a scratch file or `ao=null`) before it was fixed.
@Suite("Audio defect F5: read-back of quoted graphs", .serialized)
struct AudioDefectF5Tests {
    // MARK: F5 - read-back verification of bracketed graphs

    /// A graph with `[` `]` pads is written as `lavfi=%N%graph`; the transaction read-back rejected it and rolled back.
    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func transactionAcceptsLengthQuotedGraphs() async throws {
        let core = try MPVBackend(configuration: .init(audioEnabled: false))
        do {
            let graph = "asplit[a][b];[a][b]amix=inputs=2:normalize=0"
            let value = "lavfi=%\(graph.utf8.count)%" + graph
            let before = try await core.propertySnapshot(["af"])
            let after = try await core.applyPropertyTransaction([.string("af", value)], expectedGeneration: before.generation,
                namespace: UUID().uuidString, domain: "audio", revision: 1, fence: .init())
            #expect(after.values["af"]?.items.first?["params"]["graph"].text == graph)
            await core.close()
        } catch { await core.close(); throw error }
    }

    /// The labelled multi-instance form the audio-effect feature writes.
    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func transactionAcceptsLabelledInstances() async throws {
        let core = try MPVBackend(configuration: .init(audioEnabled: false))
        do {
            let bracketed = "asplit[a][b];[a][b]amix=inputs=2:normalize=0"
            let value = "lavfi=[volume=0.5],@mi:lavfi=[ebur128=metadata=1],@eq:lavfi=%\(bracketed.utf8.count)%" + bracketed + ",@lim:!lavfi=[alimiter=limit=0.891:level=0:latency=1]"
            let before = try await core.propertySnapshot(["af"])
            let after = try await core.applyPropertyTransaction([.string("af", value)], expectedGeneration: before.generation,
                namespace: UUID().uuidString, domain: "audio", revision: 1, fence: .init())
            let items = try #require(after.values["af"]?.items)
            #expect(items.compactMap { $0["label"].text } == ["mi", "eq", "lim"])
            #expect(items.last?["enabled"].bool == false)
            await core.close()
        } catch { await core.close(); throw error }
    }
}
