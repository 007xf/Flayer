import AppKit
import Foundation
import Testing
@testable import Flayer

/// The format pin of the audio chain (`AudioFilterChain.formatPinEntry`), proved through the coordinator on a real libmpv core: a
/// change in front of the loudness meter that alters the sample format reaching it must not make mpv re-create the meter. The meter's
/// integrated value is read before and after each change; the loud passage is 2 s at the start of a 120 s file, so a meter that kept
/// its history reads about -9 LUFS and a re-created one, which has only seen the quiet passage, reads about -49 LUFS. Every wait is on
/// the media position. The matrix writes on a paused core; the live cases further down write while audio is playing, where the verdict
/// does not depend on where in the quiet passage the write lands. Neither the wall clock nor the main actor's load can change the verdict.
/// Nothing is audible: libmpv plays to its silent `null` output.
@MainActor
@Suite("Audio format pin on a playing core", .serialized)
struct AudioChainFormatPinTests {
    /// What is done in front of or after the meter between the two readings.
    enum Change: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case equalizerOn, equalizerOff, equalizerGainChanged, secondBaseFilter
        /// `downmixAdded` and `surroundAdded` are layout-neutral stand-ins (stereo to stereo): the real multichannel `@dmx` and `@sur`
        /// graphs change the channel layout and fall under the rate/layout limit below.
        case downmixAdded, surroundAdded, limiterAddedAfter, normalizerAddedAfter
        case rateChangedInFront, layoutChangedInFront

        var testDescription: String { rawValue }
        /// The equalizer is already on when the meter is set up.
        /// Cases where a change in front of the pin alters the sample rate or the channel layout: a sample-format pin cannot hide those.
        static let notHidden: [Change] = [.rateChangedInFront, .layoutChangedInFront]
        static let hidden: [Change] = allCases.filter { !notHidden.contains($0) }
        var equalizerOnFirst: Bool { [.equalizerOff, .equalizerGainChanged, .secondBaseFilter].contains(self) }
    }

    private func position(_ core: MPVBackend) async -> Double { await core.playbackSnapshot().position }
    private func waitForPosition(_ core: MPVBackend, _ seconds: Double) async -> Bool {
        await AudioTestSupport.wait(timeout: 30) { await position(core) >= seconds }
    }
    private func afItems(_ core: MPVBackend) async throws -> [MPVPropertyValue] { try await core.propertyJSON("af").items }

    private func writeSettings(_ c: PlaybackCoordinator, _ change: (inout FlayerAudioSettings) -> Void) async {
        var settings = c.currentAudioSettings
        change(&settings)
        c.setAudioSettings(settings)
        #expect(await AudioTestSupport.wait { !c.hasPendingLegacyAdjustments })
    }

    /// A graph for `@sur` that is neutral for the loudness (a silent side file mixed in) but changes the sample format, like the real
    /// surround instances that read a file.
    private func surroundGraph(in folder: URL) async throws -> String {
        let side = folder.appendingPathComponent("side-source.wav")
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let made = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-f", "lavfi",
            "-i", "sine=frequency=1000:sample_rate=48000:duration=2", "-af", "aformat=channel_layouts=stereo,volume=0", "-c:a", "pcm_s16le", side.path])
        #expect(made.status == 0)
        return "amovie=\(AudioFilterGraph.option("filename", side.path))[side];anull[m];[m][side]amix=inputs=2:duration=first:normalize=0"
    }

    /// Runs one case and returns the meter before and after, and the `af` entries mpv reports after the change.
    private func measure(_ change: Change) async throws -> (before: Double, after: Double, items: [MPVPropertyValue]) {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "step.wav", layout: .stereo, seconds: 120, source: .stepDown(loud: 2))
        let sur = change == .surroundAdded ? try await surroundGraph(in: folder) : ""
        let harness = try AudioCoordinatorHarness(folder: folder)
        let c = harness.coordinator
        defer { harness.close() }
        do {
            try await c.open(.init(source: .url(input), autoplay: false, enginePreference: .mpv))
            let core = try #require(c.mpv)
            if change.equalizerOnFirst { await writeSettings(c) { $0.equalizerEnabled = true; $0.equalizerGains[3] = 2 } }
            try await c.setAudioInstance(.mi, graph: "ebur128=metadata=1")
            c.play()
            #expect(await waitForPosition(core, 4.5), "playback did not pass the loud passage")
            c.pause()
            #expect(await AudioTestSupport.wait { await core.playbackSnapshot().state == .paused })
            let pausedAt = await position(core)
            #expect(pausedAt > 2.5, "the pause must be on the quiet passage (t = \(pausedAt))")
            let before = try #require(await AudioTestSupport.metadata(core, "mi", "lavfi.r128.I"), "no loudness read")
            #expect(before > -30 && before < 0, "the loud passage reads \(before) LUFS")

            switch change {
            case .equalizerOn: await writeSettings(c) { $0.equalizerEnabled = true; $0.equalizerGains[3] = 2 }
            case .equalizerOff: await writeSettings(c) { $0.equalizerEnabled = false }
            case .equalizerGainChanged: await writeSettings(c) { $0.equalizerGains[3] = 5 }
            case .secondBaseFilter: await writeSettings(c) { $0.normalize = true }
            case .downmixAdded: try await c.setAudioInstance(.dmx, graph: "volume=3dB")
            case .surroundAdded: try await c.setAudioInstance(.sur, graph: sur)
            case .rateChangedInFront: try await c.setAudioInstance(.dmx, graph: "aresample=24000")
            case .layoutChangedInFront: try await c.setAudioInstance(.dmx, graph: "pan=mono|c0=0.5*c0+0.5*c1")
            case .limiterAddedAfter: try await c.setAudioInstance(.lim, graph: "alimiter=limit=0.9")
            case .normalizerAddedAfter: try await c.setAudioInstance(.norm, graph: "dynaudnorm=f=150:g=5:p=0.9:m=15:r=0.1")
            }
            let items = try await afItems(core)
            c.play()
            #expect(await waitForPosition(core, pausedAt + 2.5))
            let after = try #require(await AudioTestSupport.metadata(core, "mi", "lavfi.r128.I"))
            await c.shutdown()
            return (before, after, items)
        } catch { await c.shutdown(); throw error }
    }

    @Test(.enabled(if: AudioTestSupport.nativeAvailable), arguments: Change.hidden)
    func theMeterKeepsItsHistory(_ change: Change) async throws {
        let result = try await measure(change)
        #expect(abs(result.after - result.before) < 3, "the meter lost its history: \(result.before) -> \(result.after) LUFS (\(change))")
        // The pin stands immediately before the meter, as its own anonymous entry.
        let names = result.items.map { $0["label"].text ?? "" }
        let mi = try #require(names.firstIndex(of: "mi"))
        try #require(mi >= 1, "nothing stands in front of the meter, so there is no format pin")
        #expect(result.items[mi - 1]["name"].text == "lavfi" && names[mi - 1].isEmpty)
        #expect(result.items[mi - 1]["params"]["graph"].text == AudioEffectRecipes.formatPin, "the entry before the meter is the format pin")
    }

    /// The limit of the pin, stated so that the doc comment of `PlaybackAudioChain` is exactly true: a filter in front of the meter that
    /// changes the sample RATE or the CHANNEL LAYOUT (a rate conversion, a `channel_layouts` `aformat` of the advanced audio settings)
    /// still makes mpv re-create the meter. Not a defect of the pin; a wider pin is a separate decision.
    @Test(.enabled(if: AudioTestSupport.nativeAvailable), arguments: Change.notHidden)
    func aChangeOfRateOrLayoutInFrontStillRestartsTheMeter(_ change: Change) async throws {
        let result = try await measure(change)
        #expect(result.after < result.before - 20, "expected the documented limit (a rebuilt meter): \(result.before) -> \(result.after) LUFS (\(change))")
    }

    /// Everything that finds an entry of mpv's list does it by label, so the pin neither shifts nor is taken for an instance: bypass,
    /// replace, remove and `af-command` act on the labelled entries while the pin comes and goes with the stateful instances.
    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func thePinComesAndGoesWithTheStatefulInstancesAndShiftsNothing() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "pink.wav", layout: .stereo, seconds: 120, source: .pink)
        let harness = try AudioCoordinatorHarness(folder: folder)
        let c = harness.coordinator
        defer { harness.close() }
        do {
            // `af-command` reaches a filter only once the graph is running, so this test plays (the file is long and nothing here reads the clock).
            try await c.open(.init(source: .url(input), autoplay: true, enginePreference: .mpv))
            let core = try #require(c.mpv)
            #expect(await waitForPosition(core, 0.5))
            func shape() async throws -> [String] {
                try await afItems(core).map { ($0["label"].text ?? "-") + ($0["enabled"].bool == false ? "!" : "") }
            }
            // No stateful instance: nothing but the labelled ones, exactly what was written before the pin existed.
            try await c.setAudioInstance(.eq, graph: "volume@pre=volume=-3dB")
            #expect(try await shape() == ["eq"])
            try await c.setAudioInstance(.mi, graph: "ebur128=metadata=1")
            try await c.setAudioInstance(.norm, graph: "dynaudnorm=f=150:g=5:p=0.9:m=15:r=0.1")
            #expect(try await shape() == ["-", "mi", "norm", "eq"])
            // Bypass the meter (the pin stays: the normaliser behind it is not rewritten), replace @eq, command @eq, enable the normaliser's filter.
            try await c.setAudioInstanceBypassed(.mi)
            #expect(try await shape() == ["-", "mi!", "norm", "eq"])
            try await c.setAudioInstance(.eq, graph: "volume@pre=volume=-6dB")
            // The rebuilt graph is initialised on mpv's next audio cycle: wait on the media position, then command it.
            #expect(await waitForPosition(core, await position(core) + 1.5))
            try await c.sendAudioCommand(.eq, command: "volume", argument: "-9dB", target: "volume@pre")
            try await c.sendAudioCommand(.norm, command: "enable", argument: "0", target: "dynaudnorm")
            #expect(try await shape() == ["-", "mi!", "norm", "eq"])
            // Removing the meter moves the pin to the normaliser; removing both takes it away.
            #expect(try await c.removeAudioInstance(.mi, live: false) == .removed)
            #expect(try await shape() == ["-", "norm", "eq"])
            #expect(try await c.removeAudioInstance(.norm, live: false) == .removed)
            #expect(try await shape() == ["eq"])
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }
}

// MARK: - Writes made while the core is PLAYING

/// The cases above write on a paused core. These write while audio is playing, which is what the product does when the user switches the
/// equalizer on or off during playback: the write reaches mpv between two audio cycles and, without the format pin, makes mpv re-create
/// the meter behind it.
///
/// Built so that neither the wall clock nor the main actor's load can change the verdict:
/// - The file is 120 s long with the loud passage (2 s) at the start, so the meter reads about -9 LUFS if it keeps its history and about
///   -49 LUFS (or nothing) if it was re-created at the write, whatever the position of the write is. The write may land anywhere between
///   the first reading and the end of the file; a late main actor only moves it later.
/// - Nothing asserts when a write happened. The test asserts what the write was made on: the core reports `playing` immediately before
///   it, and the position is past the loud passage.
/// - The reading that follows a write waits for the media position to advance 2.5 s beyond the position measured after the write returned,
///   not for a time. mpv applies a new chain on its next audio cycle (a fraction of a second), so a position 2.5 s later is after the
///   rebuild whether the main actor was prompt or not; a reading taken because "enough time has passed" could precede it.
/// - Every wait is on the media position; the only timeouts are the 30 s ceilings of `waitForPosition`, which a position wait reaches
///   only if playback stops advancing.
/// - The one bound that remains is derived from the media: the reading must still be inside the file (`position < length - 1`).
extension AudioChainFormatPinTests {
    /// Which live writes are made, in order, with a reading after each one.
    enum LiveChange: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// The equalizer in the base graph is switched on (`setAudioSettings`), then the `eq` instance is added.
        case equalizerOnThenEqInstanceAdded
        /// Starting with both in place: the equalizer is switched off again, then the `eq` instance is removed.
        case equalizerOffThenEqInstanceRemoved

        var testDescription: String { rawValue }
        var startsWithEqualizer: Bool { self == .equalizerOffThenEqInstanceRemoved }
    }

    /// Runs one live case. Returns the meter before the first write, the meter after each write, and the `af` entries mpv reports at the end.
    private func measureLive(_ change: LiveChange) async throws -> (before: Double, afterEach: [Double], items: [MPVPropertyValue]) {
        _ = NSApplication.shared
        let fileSeconds = 120.0
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "step.wav", layout: .stereo, seconds: fileSeconds, source: .stepDown(loud: 2))
        let harness = try AudioCoordinatorHarness(folder: folder)
        let c = harness.coordinator
        defer { harness.close() }
        do {
            try await c.open(.init(source: .url(input), autoplay: false, enginePreference: .mpv))
            let core = try #require(c.mpv)
            if change.startsWithEqualizer {
                // Setup on the paused core, before the meter exists: the live part then starts from a chain with both in it.
                await writeSettings(c) { $0.equalizerEnabled = true; $0.equalizerGains[3] = 2 }
                try await c.setAudioInstance(.eq, graph: "volume=-3dB")
            }
            try await c.setAudioInstance(.mi, graph: "ebur128=metadata=1")
            c.play()
            #expect(await waitForPosition(core, 4.5), "playback did not pass the loud passage")
            let before = try #require(await AudioTestSupport.metadata(core, "mi", "lavfi.r128.I"), "no loudness read")
            #expect(before > -30 && before < 0, "the loud passage reads \(before) LUFS")

            var afterEach: [Double] = []
            /// One write made while playing, then a reading 2.5 s of media after it.
            func liveStep(_ name: String, _ write: () async throws -> Void) async throws {
                let atWrite = await core.playbackSnapshot()
                #expect(atWrite.state == .playing, "the write must be made while playing (\(name), state \(atWrite.state))")
                #expect(atWrite.position > 2.5, "the write must come after the loud passage (\(name), t = \(atWrite.position))")
                try await write()
                let anchor = await position(core)
                #expect(await waitForPosition(core, anchor + 2.5), "playback did not advance after \(name)")
                let atRead = await core.playbackSnapshot()
                #expect(atRead.state == .playing && atRead.position < fileSeconds - 1, "the file ended before the reading (\(name), t = \(atRead.position))")
                afterEach.append(try #require(await AudioTestSupport.metadata(core, "mi", "lavfi.r128.I"), "no loudness read after \(name)"))
            }
            switch change {
            case .equalizerOnThenEqInstanceAdded:
                try await liveStep("equalizer on") { await writeSettings(c) { $0.equalizerEnabled = true; $0.equalizerGains[3] = 2 } }
                try await liveStep("eq instance added") { try await c.setAudioInstance(.eq, graph: "volume=-3dB") }
            case .equalizerOffThenEqInstanceRemoved:
                try await liveStep("equalizer off") { await writeSettings(c) { $0.equalizerEnabled = false } }
                try await liveStep("eq instance removed") {
                    let removal = try await c.removeAudioInstance(.eq, live: false)
                    #expect(removal == .removed)
                }
            }
            let items = try await afItems(core)
            await c.shutdown()
            return (before, afterEach, items)
        } catch { await c.shutdown(); throw error }
    }

    @Test(.enabled(if: AudioTestSupport.nativeAvailable), arguments: LiveChange.allCases)
    func theMeterKeepsItsHistoryWhenTheWriteIsMadeWhilePlaying(_ change: LiveChange) async throws {
        let result = try await measureLive(change)
        try #require(result.afterEach.count == 2)
        for (step, after) in result.afterEach.enumerated() {
            #expect(abs(after - result.before) < 3, "the meter lost its history: \(result.before) -> \(after) LUFS after live write \(step + 1) (\(change))")
        }
        let names = result.items.map { $0["label"].text ?? "" }
        let mi = try #require(names.firstIndex(of: "mi"))
        try #require(mi >= 1, "nothing stands in front of the meter, so there is no format pin")
        #expect(result.items[mi - 1]["name"].text == "lavfi" && names[mi - 1].isEmpty)
        #expect(result.items[mi - 1]["params"]["graph"].text == AudioEffectRecipes.formatPin, "the entry before the meter is the format pin")
        #expect(names.filter { !$0.isEmpty } == (change == .equalizerOnThenEqInstanceAdded ? ["mi", "eq"] : ["mi"]))
    }
}
