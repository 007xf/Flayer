import AppKit
import Foundation
import Testing
@testable import Flayer

/// The audio-effect controller on a real libmpv: a software-rendered coordinator, the real controller and host, a fake device source
/// (so the "device" is chosen by the test), synthetic media. libmpv plays to its silent `null` output; nothing is audible, no device is
/// touched, no network. Gated like the other native tests.
@MainActor
@Suite("Audio effect controller on libmpv", .serialized)
struct AudioEffectControllerNativeTests {
    private struct Rig {
        let harness: AudioCoordinatorHarness
        let controller: AudioEffectController
        let source: FakeAudioDeviceSource
        let settle: ManualSettle
        let memory: AudioDeviceMemoryStore
        var c: PlaybackCoordinator { harness.coordinator }
    }

    private func makeRig(folder: URL, device: AudioDeviceReading, settings: AudioEffectSettings = AudioEffectSettings(),
                         memory: ((AudioDeviceMemoryStore) -> Void)? = nil) throws -> Rig {
        let harness = try AudioCoordinatorHarness(folder: folder)
        let service = try #require(harness.coordinator.commandRuntime?.mediaService)
        let source = FakeAudioDeviceSource(device)
        let settle = ManualSettle()
        let store = AudioDeviceMemoryStore(load: { nil }, save: { _ in })
        memory?(store)
        let monitor = AudioDeviceMonitor(source: source, settleTime: 1.5, sleep: settle.sleeper)
        let controller = AudioEffectController(host: CoordinatorAudioEffectHost(coordinator: harness.coordinator), monitor: monitor, memory: store,
                                               scheduler: LiveAudioEffectScheduler(), surround: UnavailableSurroundProvider())
        service.audioEffects = controller
        controller.apply(settings: settings)
        controller.start()
        return Rig(harness: harness, controller: controller, source: source, settle: settle, memory: store)
    }

    private func open(_ rig: Rig, _ input: URL) async throws -> MPVBackend {
        try await rig.c.open(.init(source: .url(input), autoplay: true, enginePreference: .mpv))
        let core = try #require(rig.c.mpv)
        #expect(await AudioTestSupport.wait(timeout: 30) { rig.controller.appliedPlan != nil }, "no plan after the open")
        return core
    }

    private func items(_ core: MPVBackend) async throws -> [MPVPropertyValue] { try await core.propertyJSON("af").items }

    private func labels(_ core: MPVBackend) async throws -> [String] { try await items(core).compactMap { $0["label"].text } }

    /// What mpv holds must be what the plan says: the labels in chain order and each instance's graph text.
    private func expectChain(_ core: MPVBackend, matches plan: AudioEffectPlan, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let held = try await items(core)
        let expected = plan.chain.ordered
        #expect(held.compactMap { $0["label"].text } == expected.map(\.label.rawValue), sourceLocation: sourceLocation)
        // The format pin is the one unlabelled entry: it stands directly before the first stateful instance, and only when there is one.
        let labelled = held.filter { $0["label"].text != nil }
        for (item, instance) in zip(labelled, expected) { #expect(item["params"]["graph"].text == instance.graph, "@\(instance.label.rawValue)", sourceLocation: sourceLocation) }
        let pins = held.indices.filter { held[$0]["label"].text == nil }
        if let first = expected.first(where: { $0.label.isStateful }) {
            let at = held.firstIndex { $0["label"].text == first.label.rawValue }
            #expect(pins.count == 1 && at == pins.first.map { $0 + 1 } && held[pins[0]]["params"]["graph"].text == AudioEffectRecipes.formatPin,
                    "the format pin stands before @\(first.label.rawValue)", sourceLocation: sourceLocation)
        } else {
            #expect(pins.isEmpty, "no stateful instance, no format pin", sourceLocation: sourceLocation)
        }
    }

    private func outputChannels(_ core: MPVBackend) async -> Int? {
        try? await core.propertyJSON("audio-out-params")["channel-count"].double.map(Int.init)
    }

    // MARK: 5.1 on three devices

    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func aFiveOneFileInSmartModeFollowsTheDevice() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "film51.wav", layout: .surround51, seconds: 30, source: .pink)
        var plans: [String: AudioEffectPlan] = [:]
        for (name, device) in [("headphones", AudioRig.jack), ("speakers", AudioRig.speakers), ("hdmi", AudioRig.tv)] {
            let rig = try makeRig(folder: folder, device: device)
            defer { rig.harness.close() }
            do {
                let core = try await open(rig, input)
                let plan = try #require(rig.controller.appliedPlan)
                plans[name] = plan
                #expect(plan.unavailable == nil && rig.controller.appliedInputs?.content.channelCount == 6, "\(name): the 5.1 layout was read from mpv")
                try await expectChain(core, matches: plan)
                if let want = plan.channels {
                    let property = try await core.propertyString("audio-channels")
                    #expect(property == (want == .stereo ? "stereo" : "auto-safe"), "\(name): audio-channels is \(property ?? "nil")")
                }
                if plan.channels == .stereo {
                    #expect(await AudioTestSupport.wait(timeout: 20) { await outputChannels(core) == 2 }, "\(name): the output layout is stereo")
                }
                await rig.c.shutdown()
                rig.controller.stop()
            } catch { await rig.c.shutdown(); rig.controller.stop(); throw error }
        }
        let headphones = try #require(plans["headphones"]), speakers = try #require(plans["speakers"]), hdmi = try #require(plans["hdmi"])
        #expect(headphones.instances[.dmx] != nil && speakers.instances[.dmx] != nil, "stereo devices get the dialogue-first downmix")
        #expect(speakers.instances[.dev] != nil && headphones.instances[.dev] == nil, "the built-in speakers get their curve, 5.1 on headphones does not")
        #expect(hdmi.instances[.dmx] == nil && hdmi.channels == .autoSafe, "HDMI keeps its channels")
        #expect(headphones.channels == .stereo && speakers.channels == .stereo)
    }

    // MARK: Mode switch while playing

    /// The longest time the playback position stood still during a stretch of polling (the audio clock drives it on an audio-only file).
    private func longestStall(_ samples: [(time: Double, position: Double)], from: Double, to: Double) -> Double {
        var last: (time: Double, position: Double)?
        var worst = 0.0
        for sample in samples where sample.time >= from && sample.time <= to {
            if let previous = last {
                if sample.position != previous.position { worst = max(worst, sample.time - previous.time); last = sample }
            } else { last = sample }
        }
        return worst
    }

    /// The spec gives no figure for an acceptable gap; 0.5 s is this test's own limit (a refresh seek of an exact position is the worst
    /// case audio-08 section 5.3 predicts for a file). What is measured is the longest standstill of the audio clock on the real-time
    /// `null` output, not sound: nothing was heard, and stalls shorter than the 25 ms poll cannot be seen.
    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func switchingTheModeWhilePlayingLeavesNoLongStandstill() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "film51.wav", layout: .surround51, seconds: 60, source: .pink)
        // The file is audio only (music: no automatic loudness); the explicit 轻 puts the stateful normaliser in play, so that the
        // switches to and from 原声 add and remove it while the file plays: the costly case of audio-08 section 5.3.
        var settings = AudioEffectSettings(); settings.loudness = .light
        let rig = try makeRig(folder: folder, device: AudioRig.speakers, settings: settings)
        defer { rig.harness.close() }
        do {
            let core = try await open(rig, input)
            #expect(rig.controller.appliedPlan?.instances[.norm] != nil)
            let t0 = Date()
            let recorder = Task { () -> [(Double, Double)] in
                var out: [(Double, Double)] = []
                while !Task.isCancelled {
                    out.append((Date().timeIntervalSince(t0), await core.playbackSnapshot().position))
                    try? await Task.sleep(nanoseconds: 25_000_000)
                }
                return out
            }
            try await Task.sleep(nanoseconds: 3_000_000_000)
            var switches: [(mode: AudioEffectMode, at: Double)] = []
            for mode in [AudioEffectMode.night, .voice, .original, .smart, .night, .original, .smart] {
                rig.controller.setMode(mode)
                let at = Date().timeIntervalSince(t0)
                let reached = await AudioTestSupport.wait(timeout: 20) { rig.controller.appliedPlan.map { $0.statusLine == AudioEffectPolicy.plan(self.inputs(rig, mode)).statusLine } ?? false }
                #expect(reached, "the plan of \(mode) was applied")
                switches.append((mode, at))
                try await expectChain(core, matches: try #require(rig.controller.appliedPlan))
                try await Task.sleep(nanoseconds: 3_000_000_000)
            }
            recorder.cancel()
            let samples = await recorder.value
            let baseline = longestStall(samples, from: 0.5, to: 3.0)
            var worst = 0.0
            for s in switches { worst = max(worst, longestStall(samples, from: s.at, to: s.at + 2.5)) }
            print("AUDIO-GAP-MEASURE baseline=\(baseline) worstNearSwitches=\(worst) switches=\(switches.count) polls=\(samples.count)")
            #expect(worst < 0.5, "the audio clock stood still for \(worst) s around a mode switch (baseline \(baseline) s)")
            #expect(await core.playbackSnapshot().state == .playing)
            await rig.c.shutdown(); rig.controller.stop()
        } catch { await rig.c.shutdown(); rig.controller.stop(); throw error }
    }

    private func inputs(_ rig: Rig, _ mode: AudioEffectMode) -> AudioEffectInputs {
        var inputs = rig.controller.appliedInputs ?? AudioEffectInputs(content: .stereo)
        inputs.settings.mode = mode
        inputs.jumpWasLarge = false
        return inputs
    }

    // MARK: Live

    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func aLiveItemFallsBackFromPreciseAndGetsTheDeviceDelay() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "stream.wav", layout: .stereo, seconds: 40, source: .pink)
        var settings = AudioEffectSettings(); settings.loudness = .precise
        let rig = try makeRig(folder: folder, device: AudioRig.airPods, settings: settings) { $0.setDelayOffset(0.15, uid: "uid-airpods", name: "AirPods Pro") }
        defer { rig.harness.close() }
        do {
            let core = try await open(rig, input)
            let file = try #require(rig.controller.appliedPlan)
            #expect(file.instances[.norm]?.hasPrefix("loudnorm") == true, "a file gets 精确")
            try await expectChain(core, matches: file)

            // The item becomes a live one (the resolver sets `model.live` before an open; here it is set by hand), mpv's own value is
            // knocked off, and the open hook runs again: it writes the total delay for the live item too.
            rig.c.model.live = FlayerLiveState(platform: FlayerLivePlatformInfo(id: "x", displayName: "X", brandColorHex: 0), roomID: "1", roomTitle: "room")
            try await core.setProperty("audio-delay", double: 0)
            await rig.controller.fileDidOpen()
            await rig.controller.waitForIdle()
            let live = try #require(rig.controller.appliedPlan)
            #expect(rig.controller.appliedInputs?.content.isLive == true)
            #expect(live.instances[.norm]?.hasPrefix("dynaudnorm") == true, "live cannot use 精确: \(live.instances[.norm] ?? "nil")")
            #expect(live.statusLine.contains("直播不能提前分析"))
            try await expectChain(core, matches: live)
            let delay = try #require(try await core.propertyJSON("audio-delay").double)
            #expect(abs(delay - 0.15) < 0.0005, "audio-delay of the live item is \(delay)")
            rig.c.model.live = nil
            await rig.c.shutdown(); rig.controller.stop()
        } catch { await rig.c.shutdown(); rig.controller.stop(); throw error }
    }

    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func theMeterReadsALiveItemAndABypassedStatefulInstanceStaysListed() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "stream.wav", layout: .stereo, seconds: 40, source: .stepDown(loud: 30))
        // The file is audio only, which the content layer counts as music (no automatic loudness), so the choice is explicit here.
        var settings = AudioEffectSettings(); settings.loudness = .light
        let rig = try makeRig(folder: folder, device: AudioRig.speakers, settings: settings)
        defer { rig.harness.close() }
        do {
            let core = try await open(rig, input)
            rig.c.model.live = FlayerLiveState(platform: FlayerLivePlatformInfo(id: "x", displayName: "X", brandColorHex: 0), roomID: "1", roomTitle: "room")
            await rig.controller.fileDidOpen(); await rig.controller.waitForIdle()
            #expect(await AudioTestSupport.wait(timeout: 30) { rig.controller.loudnessReadout.shortTerm != nil }, "the meter was read")
            let level = try #require(rig.controller.loudnessReadout.shortTerm)
            #expect(level > -60 && level < 0, "short-term loudness \(level)")
            // 原声 in live: the meter is bypassed (listed, disabled), the normaliser is switched off by command and stays in the chain.
            rig.controller.setMode(.original)
            #expect(await AudioTestSupport.wait(timeout: 20) { rig.controller.appliedPlan?.instances.isEmpty == true })
            let held = try await items(core)
            #expect(held.compactMap { $0["label"].text } == ["mi", "norm"])
            #expect(held.first { $0["label"].text == "mi" }?["enabled"].bool == false && held.first { $0["label"].text == "norm" }?["enabled"].bool == true)
            rig.c.model.live = nil
            await rig.c.shutdown(); rig.controller.stop()
        } catch { await rig.c.shutdown(); rig.controller.stop(); throw error }
    }

    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func commandsMoveTheRunningNormaliserWithoutRebuildingIt() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "quiet.wav", layout: .stereo, seconds: 60, source: .tone(amplitude: 0.02))
        // No settings are attached, so the controller is inert here: the test owns the chain.
        let harness = try AudioCoordinatorHarness(folder: folder)
        defer { harness.close() }
        let c = harness.coordinator
        do {
            try await c.open(.init(source: .url(input), autoplay: true, enginePreference: .mpv))
            let core = try #require(c.mpv)
            try await Task.sleep(nanoseconds: 800_000_000)
            // The meter after the normaliser shows what the listener gets.
            try await c.updateAudioInstances(set: [.norm: "dynaudnorm=f=250:g=9:p=0.9:m=8:r=0.1", .lim: "ebur128=metadata=1"], remove: [], live: false, force: true)
            func level() async -> Double? { await AudioTestSupport.metadata(core, "lim", "lavfi.r128.M") }
            // Conditions, not clock time: the normaliser first lifts the quiet tone (0.02 reads about -37 LUFS unboosted), then the commands
            // cap its gain and the level falls back.
            var boosted = -120.0
            let lifted = await AudioTestSupport.wait(timeout: 40) { boosted = await level() ?? -120; return boosted > -28 }
            #expect(lifted, "the normaliser lifted the quiet tone: \(boosted) LUFS")
            for (name, value) in [("framelen", "150"), ("gausssize", "5"), ("peak", "0.9"), ("maxgain", "1"), ("targetrms", "0.1")] {
                try await c.sendAudioCommand(.norm, command: name, argument: value, target: AudioEffectController.normalizerFilter)
            }
            var capped = 0.0
            let fell = await AudioTestSupport.wait(timeout: 40) { capped = await level() ?? 0; return capped < boosted - 10 }
            #expect(fell, "maxgain 8 -> 1 by command: \(boosted) -> \(capped) LUFS")
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }

    /// A short video with a stereo soundtrack whose level jumps by 40 dB every `period` seconds (a video, so that the content layer
    /// does not take it for music).
    private func makeJumpyVideo(in folder: URL, seconds: Double, period: Double) async throws -> URL {
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let output = folder.appendingPathComponent("jumpy.mkv")
        let tone = "aevalsrc='if(lt(mod(t,\(2 * period)),\(period)),0.5,0.005)*sin(2*PI*1000*t)|if(lt(mod(t,\(2 * period)),\(period)),0.5,0.005)*sin(2*PI*1000*t)':s=48000:d=\(seconds)"
        let made = try await BackendProcess.run(executable: ffmpeg, arguments: [
            "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=10:duration=\(seconds)", "-f", "lavfi", "-i", tone,
            "-c:v", "mpeg4", "-c:a", "pcm_s16le", "-shortest", output.path])
        #expect(made.status == 0, "ffmpeg could not generate the video")
        return output
    }

    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func aJumpyStreamFlipsToTheFastBalanceByCommandOnLibmpv() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await makeJumpyVideo(in: folder, seconds: 120, period: 8)
        let rig = try makeRig(folder: folder, device: AudioRig.speakers)
        defer { rig.harness.close() }
        do {
            let core = try await open(rig, input)
            // The item is made live (the resolver sets `model.live` before an open) and the open hook runs again.
            rig.c.model.live = FlayerLiveState(platform: FlayerLivePlatformInfo(id: "x", displayName: "X", brandColorHex: 0), roomID: "1", roomTitle: "room")
            await rig.controller.fileDidOpen(); await rig.controller.waitForIdle()
            let created = try #require(rig.controller.appliedPlan?.instances[.norm], "smart mode on a live video balances the level")
            #expect(created.contains("f=250"), "light balance first: \(created)")
            // The meter sees the 40 dB jumps, the verdict flips, and the strength moves on the running filter: the chain text stays.
            let flipped = await AudioTestSupport.wait(timeout: 60) { rig.controller.appliedPlan?.jumpIsLarge == true }
            #expect(flipped, "the jumps were noticed (spread \(String(describing: rig.controller.loudnessReadout.spread)))")
            #expect(rig.controller.appliedPlan?.loudness == .strong && !rig.controller.applyFailed)
            let held = try await items(core)
            #expect(held.compactMap { $0["label"].text } == (rig.controller.appliedPlan?.chain.ordered.map(\.label.rawValue) ?? []))
            #expect(held.first { $0["label"].text == "norm" }?["params"]["graph"].text == created, "the running filter was not rebuilt")
            rig.c.model.live = nil
            await rig.c.shutdown(); rig.controller.stop()
        } catch { await rig.c.shutdown(); rig.controller.stop(); throw error }
    }

    // MARK: Delay ledger on the real coordinator

    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func theUsersDelayKeepsItsMeaningBesideTheDeviceOffset() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "a.wav", layout: .stereo, seconds: 30, source: .pink)
        let rig = try makeRig(folder: folder, device: AudioRig.airPods) { $0.setDelayOffset(0.15, uid: "uid-airpods", name: "AirPods Pro") }
        defer { rig.harness.close() }
        do {
            let core = try await open(rig, input)
            func mpvDelay() async -> Double { (try? await core.propertyJSON("audio-delay").double) ?? .nan }
            func settles(on value: Double) async -> Bool { await AudioTestSupport.wait(timeout: 10) { abs(await mpvDelay() - value) < 0.0005 } }
            let opened = await settles(on: 0.15)
            #expect(opened, "the open writes the device part")
            rig.c.setAudioDelay(0.25)
            let summed = await settles(on: 0.40)
            #expect(summed, "user 0.25 + device 0.15")
            #expect(rig.c.userAudioDelay == 0.25)
            let shown = await AudioTestSupport.wait(timeout: 10) { abs(rig.c.model.audioDelay - 0.25) < 0.0005 }
            #expect(shown, "the delay control still shows the user's part")
            // A device edit moves only the device part.
            rig.controller.setDeviceDelay(-0.05)
            let moved = await settles(on: 0.20)
            #expect(moved, "user 0.25 + device -0.05")
            let stillShown = await AudioTestSupport.wait(timeout: 10) { abs(rig.c.model.audioDelay - 0.25) < 0.0005 }
            #expect(stillShown)
            await rig.c.shutdown(); rig.controller.stop()
        } catch { await rig.c.shutdown(); rig.controller.stop(); throw error }
    }

    // MARK: Device switch through the fake source

    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func aDeviceSwitchReappliesTheChainAndTheDelayWithoutReloadingTheOutput() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "film51.wav", layout: .surround51, seconds: 40, source: .pink)
        let harness = try AudioCoordinatorHarness(folder: folder)
        defer { harness.close() }
        let service = try #require(harness.coordinator.commandRuntime?.mediaService)
        let source = FakeAudioDeviceSource(AudioRig.speakers), settle = ManualSettle()
        let store = AudioDeviceMemoryStore(load: { nil }, save: { _ in })
        store.setDelayOffset(0.12, uid: "uid-airpods", name: "AirPods Pro")
        let controller = AudioEffectController(host: CoordinatorAudioEffectHost(coordinator: harness.coordinator),
                                               monitor: AudioDeviceMonitor(source: source, settleTime: 1.5, sleep: settle.sleeper), memory: store,
                                               scheduler: LiveAudioEffectScheduler(), surround: UnavailableSurroundProvider())
        service.audioEffects = controller
        controller.apply(settings: AudioEffectSettings()); controller.start()
        let c = harness.coordinator
        do {
            try await c.open(.init(source: .url(input), autoplay: true, enginePreference: .mpv))
            let core = try #require(c.mpv)
            #expect(await AudioTestSupport.wait(timeout: 30) { controller.appliedPlan != nil })
            let before = try #require(controller.appliedPlan)
            let device = try await core.propertyString("audio-device")
            source.current = AudioRig.airPods; source.emit(.defaultDeviceChanged)
            #expect(await AudioTestSupport.wait(timeout: 30) { settle.waiting >= 1 })
            settle.releaseAll()
            #expect(await AudioTestSupport.wait(timeout: 30) { controller.deviceRow?.deviceClass == .airPods && controller.appliedInputs?.device?.deviceClass == .airPods })
            await controller.waitForIdle()
            let after = try #require(controller.appliedPlan)
            #expect(after.instances != before.instances, "the plan of the new device differs")
            try await expectChain(core, matches: after)
            let delay = try #require(try await core.propertyJSON("audio-delay").double)
            #expect(abs(delay - 0.12) < 0.0005, "audio-delay after the switch: \(delay)")
            #expect(try await core.propertyString("audio-device") == device, "no output reload was forced")
            await c.shutdown(); controller.stop()
        } catch { await c.shutdown(); controller.stop(); throw error }
    }

    // MARK: Loudness owner and passthrough (no mpv needed)

    @Test func afterTheMigrationTheBaseGraphNeverCarriesItsOwnNormaliser() throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let harness = try AudioCoordinatorHarness(folder: folder); defer { harness.close() }
        var settings = FlayerAudioSettings(); settings.normalize = true
        let legacy = try harness.coordinator.advancedMedia.composedAudioFilters(base: settings)
        #expect(legacy.contains("dynaudnorm=f=150:g=15"), "the legacy string is unchanged until the migration has run")
        harness.coordinator.legacyNormalizerSuppressed = true
        #expect(try harness.coordinator.advancedMedia.composedAudioFilters(base: settings).isEmpty)
        settings.equalizerEnabled = true; settings.equalizerGains[2] = 3
        let withEQ = try harness.coordinator.advancedMedia.composedAudioFilters(base: settings)
        #expect(withEQ.contains("equalizer") && !withEQ.contains("dynaudnorm"), "the user's own equaliser stays independent")
    }

    @Test func theControllersInstancesDoNotStandInTheWayOfPassthrough() throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let harness = try AudioCoordinatorHarness(folder: folder); defer { harness.close() }
        harness.coordinator.audioChain.set(.mi, graph: "ebur128=metadata=1")
        var settings = FlayerAudioSettings(); settings.passthrough = true
        #expect(try harness.coordinator.advancedMedia.composedAudioFilters(base: settings).isEmpty, "with passthrough the value written is the base graph alone")
        settings.equalizerEnabled = true
        #expect(throws: (any Error).self) { try harness.coordinator.advancedMedia.composedAudioFilters(base: settings) }
    }

    @Test func theStoreMigratesTheLegacyToggleOnceBeforeTheAudioSettingsAreWritten() async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let harness = try AudioCoordinatorHarness(folder: folder); defer { harness.close() }
        let file = folder.appendingPathComponent("preferences.json")
        let store = FlayerPreferencesStore(fileURL: file)
        store.value.audio.normalize = true
        let session = FlayerSession(controller: harness.coordinator)
        let service = try #require(harness.coordinator.commandRuntime?.mediaService)
        store.attach(to: session)
        defer { service.audioEffects.stop() }
        #expect(store.value.audio.normalize == false && store.value.audioEffects.loudness == .light && store.value.audioEffects.loudnessMigrated)
        #expect(harness.coordinator.legacyNormalizerSuppressed && service.audioEffects.settings?.loudness == .light)
        // A relaunch with the flag turned on by hand does not migrate a second time.
        store.value.audio.normalize = true
        let again = FlayerPreferencesStore(fileURL: file)
        #expect(again.value.audioEffects.loudnessMigrated && again.value.audioEffects.loudness == .light)
        await harness.coordinator.shutdown()
        withExtendedLifetime(session) {}
    }
}
