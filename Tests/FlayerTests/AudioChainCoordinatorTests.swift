import AppKit
import Foundation
import Testing
@testable import Flayer

/// The labelled-instance API on a running coordinator: replace, bypass, remove, `af-command`, `af-metadata`, and
/// proof that an unchanged stateful instance survives a rebuild. libmpv plays to its silent `null` output
/// in real time; nothing is audible and no device is touched.
@MainActor
@Suite("Audio filter chain on a playing core", .serialized)
struct AudioChainCoordinatorTests {
    private func opened(_ folder: URL, _ name: String, source: AudioTestSupport.Source, seconds: Double) async throws -> (AudioCoordinatorHarness, MPVBackend) {
        let input = try await AudioTestSupport.makeMedia(in: folder, name: name, layout: .stereo, seconds: seconds, source: source)
        let harness = try AudioCoordinatorHarness(folder: folder)
        do {
            try await harness.coordinator.open(.init(source: .url(input), autoplay: true, enginePreference: .mpv))
            let core = try #require(harness.coordinator.mpv)
            // The open's background command setup writes the slots once; let it finish.
            try await Task.sleep(nanoseconds: 800_000_000)
            return (harness, core)
        } catch { await harness.coordinator.shutdown(); harness.close(); throw error }
    }

    private func afItems(_ core: MPVBackend) async throws -> [MPVPropertyValue] { try await core.propertyJSON("af").items }

    private func position(_ core: MPVBackend) async -> Double { await core.playbackSnapshot().position }

    private func waitForPosition(_ core: MPVBackend, _ seconds: Double) async -> Bool {
        await AudioTestSupport.wait(timeout: 30) { await position(core) >= seconds }
    }

    /// A stateful instance (the loudness meter) keeps its history across changes that are unrelated to it, including a write to the base
    /// graph in front of it (the equalizer), which changes the sample format that reaches the meter; the format pin
    /// (`AudioFilterChain.formatPinEntry`) is what keeps it. Built so that neither the wall clock nor the main actor's load can change
    /// the verdict: the loud passage is short and at the start of a long file, the meter is in place before playback starts, every wait is
    /// on the media position, and all unrelated writes are made while playback is paused. A meter that survives still holds the loud
    /// passage (about -9 LUFS); one that is rebuilt by a write knows only the quiet passage (about -49 LUFS).
    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func anUnchangedStatefulInstanceSurvivesAnUnrelatedChange() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "step.wav", layout: .stereo, seconds: 120, source: .stepDown(loud: 2))
        let harness = try AudioCoordinatorHarness(folder: folder)
        let c = harness.coordinator
        defer { harness.close() }
        do {
            try await c.open(.init(source: .url(input), autoplay: false, enginePreference: .mpv))
            let core = try #require(c.mpv)
            try await c.setAudioInstance(.mi, graph: "ebur128=metadata=1")
            c.play()
            #expect(await waitForPosition(core, 4.5), "playback did not pass the loud passage")
            c.pause()
            #expect(await AudioTestSupport.wait { await core.playbackSnapshot().state == .paused })
            let pausedAt = await position(core)
            #expect(pausedAt > 2.5, "the pause must be on the quiet passage (t = \(pausedAt))")
            let tags = await c.audioMetadata(.mi)
            let before = try #require(await AudioTestSupport.metadata(core, "mi", "lavfi.r128.I"), "no loudness read; tags: \(tags)")
            #expect(before > -30 && before < 0, "the loud passage reads \(before) LUFS")

            // Unrelated changes, written while paused: another labelled instance, the base graph (EQ), a slot.
            try await c.setAudioInstance(.eq, graph: "volume=-3dB")
            var settings = c.currentAudioSettings; settings.equalizerEnabled = true; settings.equalizerGains[3] = 2
            c.setAudioSettings(settings)
            #expect(await AudioTestSupport.wait { !c.hasPendingLegacyAdjustments })
            #expect(try await afItems(core).compactMap { $0["label"].text } == ["mi", "eq"])
            c.play()
            #expect(await waitForPosition(core, pausedAt + 2.5))
            let after = try #require(await AudioTestSupport.metadata(core, "mi", "lavfi.r128.I"))
            #expect(abs(after - before) < 3, "the meter lost its history: \(before) -> \(after) LUFS across unrelated changes")

            // Control: changing the instance itself rebuilds it, and its history restarts on the quiet passage.
            c.pause()
            #expect(await AudioTestSupport.wait { await core.playbackSnapshot().state == .paused })
            try await c.setAudioInstance(.mi, graph: "ebur128=metadata=1:peak=true")
            let rebuilt = await position(core)
            c.play()
            #expect(await waitForPosition(core, rebuilt + 2.5))
            let restarted = try #require(await AudioTestSupport.metadata(core, "mi", "lavfi.r128.I"))
            #expect(restarted < before - 20, "a rebuilt meter should only know the quiet passage: \(restarted) LUFS vs \(before)")
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }

    /// The same promise for changes after the meter in the chain, built the same way. The loud
    /// passage is short and at the start; the meter is in place before playback starts; the unrelated writes happen while playback is
    /// paused, on the quiet passage. A meter that survives still holds the loud passage (about -9 LUFS); one that is rebuilt by
    /// the write knows only the quiet passage (about -49 LUFS). Every wait is on the media position, so a late main actor only delays
    /// the test, and the writes are made on a paused core, so they cannot land at a different place in the media.
    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func anUnchangedStatefulInstanceSurvivesAChangeAfterIt() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "step.wav", layout: .stereo, seconds: 120, source: .stepDown(loud: 2))
        let harness = try AudioCoordinatorHarness(folder: folder)
        let c = harness.coordinator
        defer { harness.close() }
        do {
            try await c.open(.init(source: .url(input), autoplay: false, enginePreference: .mpv))
            let core = try #require(c.mpv)
            try await c.setAudioInstance(.mi, graph: "ebur128=metadata=1")
            c.play()
            #expect(await waitForPosition(core, 4.5), "playback did not pass the loud passage")
            c.pause()
            #expect(await AudioTestSupport.wait { await core.playbackSnapshot().state == .paused })
            let pausedAt = await position(core)
            #expect(pausedAt > 2.5, "the pause must be on the quiet passage (t = \(pausedAt))")
            let before = try #require(await AudioTestSupport.metadata(core, "mi", "lavfi.r128.I"), "no loudness read")
            #expect(before > -30 && before < 0, "the loud passage reads \(before) LUFS")

            // Unrelated changes after the meter in the chain, written while paused: another instance, then one more.
            try await c.setAudioInstance(.eq, graph: "volume=-3dB")
            try await c.setAudioInstance(.lim, graph: "alimiter=limit=0.9")
            #expect(try await afItems(core).compactMap { $0["label"].text } == ["mi", "eq", "lim"])
            c.play()
            #expect(await waitForPosition(core, pausedAt + 2.5))
            let after = try #require(await AudioTestSupport.metadata(core, "mi", "lavfi.r128.I"))
            #expect(abs(after - before) < 3, "the meter lost its history: \(before) -> \(after) LUFS across unrelated changes")

            // Control: changing the instance itself rebuilds it, and its history restarts on the quiet passage.
            c.pause()
            #expect(await AudioTestSupport.wait { await core.playbackSnapshot().state == .paused })
            try await c.setAudioInstance(.mi, graph: "ebur128=metadata=1:peak=true")
            let rebuilt = await position(core)
            c.play()
            #expect(await waitForPosition(core, rebuilt + 2.5))
            let restarted = try #require(await AudioTestSupport.metadata(core, "mi", "lavfi.r128.I"))
            #expect(restarted < before - 20, "a rebuilt meter should only know the quiet passage: \(restarted) LUFS vs \(before)")
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }

    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func replaceBypassRemoveAndCommandWhilePlaying() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let (harness, core) = try await opened(folder, "pink.wav", source: .pink, seconds: 40)
        let c = harness.coordinator
        defer { harness.close() }
        do {
            // The meter sits in the last instance here so that its reading shows what the instances before it do.
            try await c.setAudioInstance(.mi, graph: "ebur128=metadata=1")
            try await c.setAudioInstance(.eq, graph: "volume@pre=volume=0dB")
            try await c.setAudioInstance(.lim, graph: "ebur128=metadata=1")
            func level() async throws -> Double {
                try await Task.sleep(nanoseconds: 1_300_000_000)
                return try #require(await AudioTestSupport.metadata(core, "lim", "lavfi.r128.M"), "no momentary loudness at @lim")
            }
            let reference = try await level()
            #expect(await c.audioMetadata(.mi)["lavfi.r128.I"] != nil, "the readable tags of the meter instance")

            // af-command to a label reaches the filter inside the instance without rebuilding it.
            try await c.sendAudioCommand(.eq, command: "volume", argument: "-20dB", target: "volume@pre")
            let commanded = try await level()
            #expect(abs((reference - commanded) - 20) < 2.5, "af-command moved the level by \(reference - commanded) dB, not 20")
            #expect(try await afItems(core).compactMap { $0["label"].text } == ["mi", "eq", "lim"])

            // Replace one instance while playing: new graph, playback goes on, the others are untouched.
            try await c.setAudioInstance(.eq, graph: "volume@pre=volume=-10dB")
            let replaced = try await level()
            #expect(abs((reference - replaced) - 10) < 2.5, "replaced instance attenuates \(reference - replaced) dB, not 10")
            #expect(try await afItems(core)[2]["params"]["graph"].text == "volume@pre=volume=-10dB")
            #expect(await core.playbackSnapshot().state == .playing)

            // Bypass: still listed, disabled, no processing; stateful meter before it keeps running.
            try await c.setAudioInstanceBypassed(.eq)
            let bypassed = try await level()
            #expect(abs(bypassed - reference) < 2.5, "bypassed instance still processes: \(bypassed) vs \(reference)")
            let items = try await afItems(core)
            #expect(items.map { $0["enabled"].bool } == [true, true, false, true])
            try await c.setAudioInstanceBypassed(.eq, false)
            #expect(abs(try await level() - (reference - 10)) < 2.5)

            // Remove.
            #expect(try await c.removeAudioInstance(.eq) == .removed)
            #expect(try await afItems(core).compactMap { $0["label"].text } == ["mi", "lim"])
            #expect(try await c.removeAudioInstance(.eq) == .notPresent)
            #expect(abs(try await level() - reference) < 2.5)
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }

    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func aStatefulInstanceIsBypassedNotRemovedWhileLive() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let (harness, core) = try await opened(folder, "pink.wav", source: .pink, seconds: 20)
        let c = harness.coordinator
        defer { harness.close() }
        do {
            try await c.setAudioInstance(.mi, graph: "ebur128=metadata=1")
            try await c.setAudioInstance(.eq, graph: "volume=-3dB")
            // A live source: the decision is the live flag (the open source decides it in the application).
            #expect(try await c.removeAudioInstance(.mi, live: true) == .bypassed)
            #expect(try await c.removeAudioInstance(.eq, live: true) == .removed)
            let items = try await afItems(core)
            #expect(items.compactMap { $0["label"].text } == ["mi"])
            #expect(items.first { $0["label"].text == "mi" }?["enabled"].bool == false)
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }

    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func aFailedWriteLeavesTheChainAsItWas() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let (harness, core) = try await opened(folder, "pink.wav", source: .pink, seconds: 10)
        let c = harness.coordinator
        defer { harness.close() }
        do {
            try await c.setAudioInstance(.eq, graph: "volume=-3dB")
            var failed = false
            do { try await c.setAudioInstance(.dev, graph: "nosuchfilter=1") } catch { failed = true }
            // mpv may accept the string and fail later, or reject it now; either way the model must match what mpv holds.
            let labels = try await afItems(core).compactMap { $0["label"].text }
            #expect(failed ? c.audioChain[.dev] == nil && labels == ["eq"] : c.audioChain[.dev] != nil && labels.contains("dev"))
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }

    /// What bypass means for a stateful instance, observed on mpv 0.41: the entry stays in the list as disabled
    /// (so its label and place are kept and no other instance is rebuilt), and mpv does not instantiate a
    /// disabled entry, so its history restarts when it is enabled again.
    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func bypassingAStatefulInstanceKeepsTheOthersAndRestartsItsOwnHistory() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let (harness, core) = try await opened(folder, "step.wav", source: .stepDown(loud: 8), seconds: 20)
        let c = harness.coordinator
        defer { harness.close() }
        do {
            try await c.setAudioInstance(.mi, graph: "ebur128=metadata=1")
            try await c.setAudioInstance(.norm, graph: "dynaudnorm=f=150:g=5:p=0.9:m=15:r=0.1")
            let start = await position(core)
            #expect(await waitForPosition(core, start + 2.0))
            let loud = try #require(await AudioTestSupport.metadata(core, "mi", "lavfi.r128.I"))
            try await c.setAudioInstanceBypassed(.mi)
            #expect(try await afItems(core).map { $0["enabled"].bool } == [true, false, true])
            #expect(await waitForPosition(core, 11.5))
            try await c.setAudioInstanceBypassed(.mi, false)
            #expect(await waitForPosition(core, 15.0))
            let again = try #require(await AudioTestSupport.metadata(core, "mi", "lavfi.r128.I"))
            #expect(loud > -30 && again < loud - 20, "a re-enabled meter only knows what played since: \(loud) then \(again) LUFS")
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }

    /// The bypass that keeps a filter's state: `af-command <label> enable 0|1` for filters that have the timeline
    /// flag (`dynaudnorm`, `equalizer`, `volume`, `alimiter`, ...). The instance is neither removed nor rebuilt.
    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func enableCommandBypassesAFilterInPlace() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let (harness, core) = try await opened(folder, "pink.wav", source: .pink, seconds: 30)
        let c = harness.coordinator
        defer { harness.close() }
        do {
            try await c.setAudioInstance(.norm, graph: "dynaudnorm=f=150:g=5:p=0.9:m=15:r=0.1")
            try await c.setAudioInstance(.lim, graph: "ebur128=metadata=1")
            func level() async throws -> Double {
                try await Task.sleep(nanoseconds: 1_500_000_000)
                return try #require(await AudioTestSupport.metadata(core, "lim", "lavfi.r128.M"))
            }
            let normalised = try await level()
            let before = try await afItems(core)
            try await c.sendAudioCommand(.norm, command: "enable", argument: "0", target: "dynaudnorm")
            let plain = try await level()
            #expect(normalised - plain > 3, "the normaliser raised quiet pink noise by only \(normalised - plain) dB")
            try await c.sendAudioCommand(.norm, command: "enable", argument: "1", target: "dynaudnorm")
            #expect(abs(try await level() - normalised) < 3)
            // The list never changed: the same two enabled entries, nothing rebuilt.
            #expect(try await afItems(core) == before)
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }
}
