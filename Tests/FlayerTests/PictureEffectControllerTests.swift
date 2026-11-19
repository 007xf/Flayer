import Foundation
import Testing
@testable import Flayer

// Fakes for the controller's outside world: the player, the clock and the power state.

@MainActor
final class FakePictureEffectHost: PictureEffectHost {
    var supportsEffects = true
    var coreIdentity: ObjectIdentifier?
    var qualityCeiling = 3
    var media: PictureEffectMedia? = PictureEffectMedia(sourceURL: URL(fileURLWithPath: "/media/clip.mkv"), width: 1600, height: 900,
                                                        frameRate: 24, codec: "h264", duration: 600)
    var playback = PictureEffectPlayback(isPlaying: true, rate: 1, position: 0)
    /// 1600x900 (1.44 Mpx): the largest common source that still gets the neural rung, in the "1080" learned-key class.
    var numbers: [String: Double] = ["dwidth": 1600, "dheight": 900, "container-fps": 24]
    var flags: [String: Bool] = [:]
    var output: (width: Double, height: Double)? = (3840, 2160)
    var failures: [FlayerVideoCommandService.ShaderFailure] = []
    private(set) var applied: [(plan: PictureEffectPlan?, shaders: Bool, options: Bool)] = []
    private(set) var notices: [String] = []
    private(set) var reads: [String] = []
    var playbackHandler: (@MainActor () -> Void)?
    var sizeHandler: (@MainActor () -> Void)?

    var beingDrawn = true
    var isVideoBeingDrawn: Bool { beingDrawn }
    var countersAvailable = true
    func number(_ property: String) async -> Double? {
        reads.append(property)
        if !countersAvailable, property.hasSuffix("frame-count") { return nil }
        return numbers[property]
    }
    func flag(_ property: String) async -> Bool? { reads.append(property); return flags[property] }
    func outputSize() async -> (width: Double, height: Double)? { output }
    func apply(_ plan: PictureEffectPlan?, shaders: Bool, options: Bool) async -> [FlayerVideoCommandService.ShaderFailure] {
        applied.append((plan, shaders, options)); return failures
    }
    func notify(_ text: String) { notices.append(text) }
    func observePlayback(_ handler: @escaping @MainActor () -> Void) { playbackHandler = handler }
    func observeOutputSize(_ handler: @escaping @MainActor () -> Void) { sizeHandler = handler }
    func stopObserving() { playbackHandler = nil; sizeHandler = nil }

    var shaderApplications: Int { applied.filter(\.shaders).count }
    var lastPlan: PictureEffectPlan? { applied.last?.plan }
}

@MainActor
final class FakePictureEffectClock: PictureEffectScheduling {
    var now: TimeInterval = 100
    private var timers: [(id: Int, due: TimeInterval, work: @MainActor () -> Void)] = []
    private var counter = 0
    var pending: Int { timers.count }

    func schedule(after seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) -> PictureEffectTimer {
        counter += 1
        let id = counter
        timers.append((id, now + seconds, work))
        return PictureEffectTimer(cancel: { [weak self] in
            MainActor.assumeIsolated { self?.timers.removeAll { $0.id == id } }
        })
    }

    /// Runs every timer due within `seconds`, in order, moving the clock along.
    func advance(by seconds: TimeInterval, settling controller: PictureEffectController, each: (@MainActor () -> Void)? = nil) async {
        let end = now + seconds
        while let next = timers.filter({ $0.due <= end }).min(by: { $0.due < $1.due }) {
            let step = max(next.due - now, 0)
            now = max(now, next.due)
            timers.removeAll { $0.id == next.id }
            if step > 0 { each?() }
            next.work()
            await controller.waitForIdle()
        }
        now = end
    }
}

@MainActor
final class FakePictureEffectPower: PictureEffectPowerSource {
    var state = PictureEffectPowerState()
    var gpuClass: PictureEffectGPUClass = .appleSilicon
    private var handler: (@MainActor () -> Void)?
    var isObserving: Bool { handler != nil }
    func startObserving(_ handler: @escaping @MainActor () -> Void) { self.handler = handler }
    func stopObserving() { handler = nil }
    func change(_ edit: (inout PictureEffectPowerState) -> Void) { edit(&state); handler?() }
}

@Suite("Picture effect controller")
@MainActor
struct PictureEffectControllerTests {
    @MainActor struct Rig {
        let host = FakePictureEffectHost()
        let clock = FakePictureEffectClock()
        let power = FakePictureEffectPower()
        let controller: PictureEffectController

        init(mode: PictureEffectMode = .smart) {
            controller = PictureEffectController(host: host, power: power, scheduler: clock)
            var settings = PictureEffectSettings()
            settings.mode = mode; settings.migrated = true
            controller.apply(settings: settings)
        }

        /// Plays `seconds` of 1 s steps; the position follows the clock and `lateFramesPerSecond` accumulate.
        func play(_ seconds: Int, late lateFramesPerSecond: Double = 0, delayed delayedPerSecond: Double = 0) async {
            for _ in 0..<seconds {
                await clock.advance(by: 1, settling: controller) {
                    host.playback.position += host.playback.rate
                    host.numbers["frame-drop-count", default: 0] += lateFramesPerSecond
                    host.numbers["vo-delayed-frame-count", default: 0] += delayedPerSecond
                }
            }
        }
    }

    // MARK: Open and apply

    @Test func openingPlansForTheMeasuredPictureAndAppliesOnce() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.shaders == ["fsrcnnx8"] && rig.host.lastPlan?.level == 3)
        #expect(rig.host.applied.count == 1 && rig.host.applied[0].shaders && rig.host.applied[0].options)
        #expect(rig.controller.shaderOverride?.ids == ["fsrcnnx8"])
        #expect(rig.controller.statusLine == rig.host.lastPlan?.explanation)
        // A second plan equal to the applied one writes nothing.
        rig.controller.outputSizeMayHaveChanged()
        await rig.clock.advance(by: 1, settling: rig.controller)
        #expect(rig.host.applied.count == 1)
    }

    @Test func aOneToOnePictureGetsNoUpscaler() async {
        let rig = Rig()
        rig.host.output = (1920, 1080)
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.shaders == [] && rig.host.lastPlan?.level == 1)
    }

    // Pinned value changed on purpose (review finding): an unmeasured output used to be planned as 1:1, which wrote
    // an empty list and a wrong explanation on every open. Now nothing is planned or applied until the renderer has drawn.
    @Test func anUnknownOutputSizeWaitsForTheDrawSizeInsteadOfPlanningOneToOne() async {
        let rig = Rig()
        rig.host.output = nil
        await rig.controller.fileDidOpen()
        #expect(rig.host.applied.isEmpty && rig.controller.appliedPlan == nil)
        #expect(rig.controller.statusLine == FL("等待片源信息"))
        rig.host.output = (3840, 2160)
        rig.host.sizeHandler?()
        await rig.clock.advance(by: 1, settling: rig.controller)
        #expect(rig.host.lastPlan?.shaders == ["fsrcnnx8"] && rig.host.applied.count == 1)
    }

    @Test func aLocalFileUsesItsAverageRateUntilMpvReportsTheStreamRate() async {
        let rig = Rig()
        // 600 s at 4 MB is far below 0.07 bits per pixel: compressed, so no heavy upscaler.
        // 150 MB over 600 s is 2 Mbit/s: 0.04 bits per pixel at 1080p24, compressed but not very low.
        rig.host.media?.fileSize = 150_000_000
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.shaders == [] && rig.host.lastPlan?.reasons.contains(.compressedSource) == true)
        // The same file at 6 Mbit/s is clean.
        let clean = Rig()
        clean.host.media?.fileSize = 450_000_000
        await clean.controller.fileDidOpen()
        #expect(clean.host.lastPlan?.shaders == ["fsrcnnx8"])
    }

    @Test func nothingHappensOffTheMpvOpenGLPath() async {
        let rig = Rig()
        rig.host.supportsEffects = false
        await rig.controller.fileDidOpen()
        #expect(rig.host.applied.isEmpty)
    }

    // MARK: Debounce and triggers

    @Test func outputSizeChangesAreDebouncedAndReplanOnce() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        rig.host.output = (1920, 1080)
        for _ in 0..<5 { rig.controller.outputSizeMayHaveChanged(); await rig.clock.advance(by: 0.1, settling: rig.controller) }
        #expect(rig.host.applied.count == 1, "still inside the debounce window")
        await rig.clock.advance(by: 0.5, settling: rig.controller)
        #expect(rig.host.applied.count == 2 && rig.host.lastPlan?.shaders == [])
        #expect(rig.clock.pending >= 0)
    }

    @Test func theRendererSizeCallbackDrivesTheSameDebounce() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        rig.host.output = (2560, 1440)      // 1.33x: still fsrcnnx8, nothing to write
        rig.host.sizeHandler?()
        await rig.clock.advance(by: 0.39, settling: rig.controller)
        #expect(rig.host.reads.filter { $0 == "dwidth" }.count == 1)
        await rig.clock.advance(by: 0.02, settling: rig.controller)
        #expect(rig.host.reads.filter { $0 == "dwidth" }.count == 2)
        #expect(rig.host.applied.count == 1)
    }

    @Test func modeChangesReplanAndCustomHandsBackTheUserState() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        var settings = rig.controller.settings!
        settings.mode = .anime
        rig.controller.apply(settings: settings)
        await rig.controller.waitForIdle()
        #expect(rig.host.lastPlan?.shaders.last == "cflLite" && rig.host.lastPlan?.level == 3)
        settings.mode = .custom
        rig.controller.apply(settings: settings)
        await rig.controller.waitForIdle()
        #expect(rig.host.applied.last?.plan == nil && rig.host.applied.last?.shaders == true && rig.host.applied.last?.options == true)
        #expect(!rig.controller.isControlling && rig.controller.shaderOverride == nil)
        // Back to smart: planned again.
        settings.mode = .smart
        rig.controller.apply(settings: settings)
        await rig.controller.waitForIdle()
        #expect(rig.host.lastPlan?.shaders == ["fsrcnnx8"])
    }

    @Test func settingsThatDoNotAffectPlansDoNotReplan() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        let count = rig.host.applied.count
        var settings = rig.controller.settings!
        settings.learnedCeilings["x/y/z"] = 1
        rig.controller.apply(settings: settings)
        await rig.controller.waitForIdle()
        #expect(rig.host.applied.count == count)
        settings.limitOnBattery = false
        rig.controller.apply(settings: settings)
        await rig.controller.waitForIdle()
        #expect(rig.host.applied.count == count, "same plan on mains")
    }

    @Test func powerAndThermalChangesReplan() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        #expect(rig.power.isObserving)
        rig.power.change { $0.lowPowerMode = true }
        await rig.controller.waitForIdle()
        #expect(rig.host.lastPlan?.level == 1 && rig.host.lastPlan?.reasons.contains(.powerSaving) == true)
        rig.power.change { $0.lowPowerMode = false; $0.onBattery = true }
        await rig.controller.waitForIdle()
        #expect(rig.host.lastPlan?.level == 2 && rig.host.lastPlan?.shaders == ["ravuLiteR3"])
        rig.power.change { $0.thermal = .serious }
        await rig.controller.waitForIdle()
        #expect(rig.host.lastPlan?.level == 1)
        rig.power.change { $0.thermal = .nominal; $0.onBattery = false }
        await rig.controller.waitForIdle()
        #expect(rig.host.lastPlan?.level == 3)
    }

    @Test func theBatteryLimitCanBeSwitchedOff() async {
        let rig = Rig()
        rig.power.state.onBattery = true
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.level == 2)
        var settings = rig.controller.settings!
        settings.limitOnBattery = false
        rig.controller.apply(settings: settings)
        await rig.controller.waitForIdle()
        #expect(rig.host.lastPlan?.level == 3)
    }

    @Test func theBitrateBecomingKnownReplansAtMostOncePerFile() async {
        let rig = Rig()
        rig.host.media?.sourceURL = URL(string: "https://example.com/live.m3u8")     // network: compressed until known
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.level == 1 && rig.host.lastPlan?.reasons.contains(.assumedCompressed) == true)
        #expect(rig.host.lastPlan?.reasons.contains(.compressedSource) == false, "an assumption is not presented as a measurement")
        await rig.clock.advance(by: 2.9, settling: rig.controller)
        #expect(rig.host.applied.count == 1)
        rig.host.numbers["video-bitrate"] = 20_000_000
        await rig.clock.advance(by: 0.2, settling: rig.controller)
        #expect(rig.host.applied.count == 2 && rig.host.lastPlan?.shaders == ["fsrcnnx8"])
        rig.host.numbers["video-bitrate"] = 500_000
        await rig.clock.advance(by: 10, settling: rig.controller)
        #expect(rig.host.lastPlan?.shaders == ["fsrcnnx8"], "the second probe is cancelled; no further bitrate re-plan")
    }

    @Test func aBitrateKnownAtOpenSchedulesNoProbe() async {
        let rig = Rig()
        rig.host.numbers["video-bitrate"] = 20_000_000
        await rig.controller.fileDidOpen()
        let probes = rig.clock.pending
        #expect(probes <= 1, "only the guard timer remains")
    }

    @Test func animeHintsReplanForTheCurrentFileOnly() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        let media = rig.host.media!.sourceURL!
        rig.controller.noteDandanplayMatch(type: "tvseries", media: URL(fileURLWithPath: "/media/other.mkv"))
        await rig.controller.waitForIdle()
        #expect(rig.host.lastPlan?.shaders == ["fsrcnnx8"], "a match for another file is no hint")
        rig.controller.noteDandanplayMatch(type: "jpdrama", media: media)
        await rig.controller.waitForIdle()
        #expect(rig.host.lastPlan?.shaders == ["fsrcnnx8"], "live-action types are no hint")
        rig.controller.noteDandanplayMatch(type: "TVSeries", media: media)
        await rig.controller.waitForIdle()
        #expect(rig.host.lastPlan?.shaders == MPVShaderLibrary.animeChainIDs(.c) && rig.host.lastPlan?.reasons.contains(.animeContent) == true)
        // A new file forgets the hint.
        rig.host.media?.sourceURL = URL(fileURLWithPath: "/media/next.mkv")
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.shaders == ["fsrcnnx8"])
    }

    @Test func mediaServerGenresSelectAnimeByTheirNames() async {
        for (genres, anime) in [(["Drama"], false), (["Animation", "Comedy"], true), (["anime"], true), (["动画"], true), ([], false)] {
            let rig = Rig()
            await rig.controller.fileDidOpen()
            rig.controller.noteMediaServerGenres(genres, media: rig.host.media!.sourceURL!)
            await rig.controller.waitForIdle()
            #expect((rig.host.lastPlan?.shaders.first == "anime4kClamp") == anime, Comment(rawValue: "\(genres)"))
        }
    }

    @Test func aHintBeforeTheOpenFinishesStillCounts() async {
        let rig = Rig()
        rig.controller.noteMediaServerGenres(["Anime"], media: rig.host.media!.sourceURL!)
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.shaders.first == "anime4kClamp")
    }

    @Test func shadersThatFailToLoadAreReplannedWithoutThem() async {
        let rig = Rig()
        rig.host.failures = [.init(id: "fsrcnnx8", reason: "broken")]
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.shaders == ["ravuLiteR3"] && rig.host.shaderApplications == 2)
    }

    // MARK: Run-time guard

    @Test func lateFramesStepTheLevelDownOnceAndNoteIt() async {
        let rig = Rig()
        var saved: [PictureEffectSettings] = []
        rig.controller.onSettingsChange = { saved.append($0) }
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.level == 3)
        // 3 late frames a second against 24 fps: 12 % of the frames.
        await rig.play(6, late: 2, delayed: 1)
        #expect(rig.host.lastPlan?.level == 3, "inside the settle time and the first window")
        await rig.play(2, late: 2, delayed: 1)
        #expect(rig.host.lastPlan?.level == 2 && rig.host.lastPlan?.shaders == ["ravuLiteR3"])
        #expect(rig.host.notices == [FL("画面效果已自动降一档：渲染跟不上")])
        // Pinned value changed on purpose (review finding): one slow window is only noted, not yet remembered.
        #expect(saved.last?.pendingCeilings["1080/std/9"] == 2 && saved.last?.learnedCeilings.isEmpty == true)
        #expect(rig.controller.settings?.learnedCeilings.isEmpty == true)
        // One step per window: the next 4 s do nothing even while frames stay late.
        await rig.play(4, late: 2, delayed: 1)
        #expect(rig.host.lastPlan?.level == 2 && rig.host.notices.count == 1)
    }

    @Test func aSlowMachineEndsAtLevelOneAndNeverGoesBackUp() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        await rig.play(40, late: 3)
        #expect(rig.host.lastPlan?.level == 1)
        #expect(rig.controller.settings?.learnedCeilings["1080/std/9"] == 1, "a second slow window in the same file confirms it")
        #expect(rig.controller.settings?.pendingCeilings.isEmpty == true)
        let applications = rig.host.shaderApplications
        // The picture gets smaller and bigger again: the file never climbs back above its cap.
        rig.host.output = (1920, 1080); rig.controller.outputSizeMayHaveChanged()
        await rig.clock.advance(by: 1, settling: rig.controller)
        rig.host.output = (3840, 2160); rig.controller.outputSizeMayHaveChanged()
        await rig.clock.advance(by: 1, settling: rig.controller)
        #expect(rig.host.lastPlan?.level == 1)
        #expect(rig.host.shaderApplications >= applications)
        #expect(rig.host.numbers["frame-drop-count"]! > 0)
    }

    @Test func theSameStepDownInASecondFileConfirmsTheCeiling() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        await rig.play(8, late: 2, delayed: 1)
        #expect(rig.host.lastPlan?.level == 2)
        #expect(rig.controller.settings?.learnedCeilings.isEmpty == true && rig.controller.settings?.pendingCeilings["1080/std/9"] == 2)
        // The next file starts at the top again (nothing is remembered yet), steps down again, and now it is kept.
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.level == 3)
        await rig.play(8, late: 2, delayed: 1)
        #expect(rig.host.lastPlan?.level == 2)
        #expect(rig.controller.settings?.learnedCeilings["1080/std/9"] == 2 && rig.controller.settings?.pendingCeilings.isEmpty == true)
        // From now on the third file starts at the lower rung.
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.level == 2)
    }

    @Test func aWarmMachineAThrottledDecoderAndAHiddenVideoAreNotJudged() async {
        // Thermal state fair: no verdict however many frames are late.
        let warm = Rig()
        warm.power.state.thermal = .fair
        await warm.controller.fileDidOpen()
        await warm.play(20, late: 3)
        #expect(warm.host.lastPlan?.level == 3 && warm.host.notices.isEmpty && warm.controller.settings?.pendingCeilings.isEmpty == true)
        // The decoder itself drops frames (software decoding): not the shaders' fault.
        let decoder = Rig()
        await decoder.controller.fileDidOpen()
        for _ in 0..<20 {
            decoder.host.numbers["decoder-frame-drop-count", default: 0] += 1
            await decoder.play(1, late: 3)
        }
        #expect(decoder.host.lastPlan?.level == 3 && decoder.host.notices.isEmpty)
        // The window is minimised or covered: the video is not drawn.
        let hidden = Rig()
        hidden.host.beingDrawn = false
        await hidden.controller.fileDidOpen()
        await hidden.play(20, late: 3)
        #expect(hidden.host.lastPlan?.level == 3 && hidden.host.notices.isEmpty)
        // Once it is drawn again the guard waits out the settle time and then judges as usual.
        hidden.host.beingDrawn = true
        await hidden.play(10, late: 3)
        #expect(hidden.host.lastPlan?.level == 2)
    }

    @Test func fieldRateDeinterlacingCountsTheRenderedFrameRate() async {
        // A 1080i50 file: mpv reports 25 for the container and 50 for the deinterlacer's output.
        let rig = Rig()
        rig.host.numbers["container-fps"] = 25
        rig.host.numbers["estimated-vf-fps"] = 50
        await rig.controller.fileDidOpen()
        #expect(rig.controller.appliedInputs?.frameRate == 50)
        #expect(rig.host.lastPlan?.reasons.contains(.highFrameRate) == true)
        #expect(PictureEffectSettings.learnedKey(for: rig.controller.appliedInputs!) == "1080/hfr/9")
        // Before the output rate is known, the deinterlace switch doubles the container rate.
        let early = Rig()
        early.host.numbers["container-fps"] = 12.5
        early.host.flags["deinterlace"] = true
        await early.controller.fileDidOpen()
        #expect(early.controller.appliedInputs?.frameRate == 25)
        // Progressive material and a mode that keeps the frame count are left alone.
        let plain = Rig()
        plain.host.numbers["container-fps"] = 24; plain.host.numbers["estimated-vf-fps"] = 24
        await plain.controller.fileDidOpen()
        #expect(plain.controller.appliedInputs?.frameRate == 24)
        let same = Rig()
        same.host.numbers["container-fps"] = 25; same.host.numbers["estimated-vf-fps"] = 25; same.host.flags["deinterlace"] = true
        await same.controller.fileDidOpen()
        #expect(same.controller.appliedInputs?.frameRate == 25)
    }

    @Test func doesNotStepDownBelowTheThresholdOrAtLevelOne() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        // 6 late frames over 5 s is exactly 5 % of 120: not more than 5 %.
        await rig.play(20, late: 1.2)
        #expect(rig.host.lastPlan?.level == 3 && rig.host.notices.isEmpty)
        let low = Rig()
        low.power.state.lowPowerMode = true
        await low.controller.fileDidOpen()
        #expect(low.host.lastPlan?.level == 1)
        await low.play(20, late: 5)
        #expect(low.host.notices.isEmpty, "the guard only watches plans above level 1")
        #expect(low.clock.pending == 0, "and runs no timer for them")
    }

    @Test func pausedPlaybackSamplesNothingAndLeavesNoTimer() async {
        let rig = Rig()
        rig.host.numbers["video-bitrate"] = 20_000_000       // known: no probe timers either
        await rig.controller.fileDidOpen()
        rig.host.playback.isPlaying = false
        rig.host.playbackHandler?()
        let before = rig.host.reads.count
        await rig.play(30, late: 5)
        #expect(rig.host.reads.count == before && rig.clock.pending == 0 && rig.host.notices.isEmpty)
        // Resuming starts a quiet period, then sampling again.
        rig.host.playback.isPlaying = true
        rig.host.playbackHandler?()
        await rig.play(12, late: 5)
        #expect(rig.host.lastPlan?.level == 2)
    }

    @Test func fastPlaybackIsNotJudged() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        rig.host.playback.rate = 1.5
        rig.host.playbackHandler?()
        await rig.play(30, late: 5)
        #expect(rig.host.lastPlan?.level == 3 && rig.host.notices.isEmpty)
        rig.host.playback.rate = 1.01
        rig.host.playbackHandler?()
        await rig.play(12, late: 5)
        #expect(rig.host.lastPlan?.level == 2, "1.01x still counts as normal speed")
    }

    @Test func aSeekRestartsTheWindow() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        await rig.play(8, late: 0)
        // Late frames only during a stretch cut short by seeks every few seconds.
        for _ in 0..<4 {
            rig.host.flags["seeking"] = true
            await rig.play(1, late: 5)
            rig.host.flags["seeking"] = false
            await rig.play(3, late: 5)
        }
        #expect(rig.host.lastPlan?.level == 3 && rig.host.notices.isEmpty)
        // A position jump between samples counts as a seek as well.
        for _ in 0..<4 {
            rig.host.playback.position += 120
            await rig.play(3, late: 5)
        }
        #expect(rig.host.lastPlan?.level == 3)
        await rig.play(10, late: 5)
        #expect(rig.host.lastPlan?.level == 2)
    }

    @Test func unreadableCountersJudgeNothing() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        rig.host.countersAvailable = false
        await rig.play(30, late: 5)
        #expect(rig.host.lastPlan?.level == 3)
    }

    @Test func aLearnedCeilingStartsTheNextFileLower() async {
        let rig = Rig()
        var settings = rig.controller.settings!
        settings.learnedCeilings["1080/std/9"] = 1
        rig.controller.apply(settings: settings)
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.level == 1 && rig.host.lastPlan?.reasons.contains(.learnedLimit) == true)
        // Another kind of material is unaffected.
        rig.host.numbers["container-fps"] = 60
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.level == 2, "60 fps is its own class (and one step lower by itself)")
    }

    @Test func clearingTheLearnedCeilingsRestoresTheLevel() async {
        let rig = Rig()
        var settings = rig.controller.settings!
        settings.learnedCeilings["1080/std/9"] = 1
        rig.controller.apply(settings: settings)
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.level == 1)
        rig.controller.clearLearnedCeilings()
        await rig.controller.waitForIdle()
        #expect(rig.host.lastPlan?.level == 3 && rig.controller.settings?.learnedCeilings.isEmpty == true)
    }

    @Test func learnedKeysClassifySourceFrameRateAndOutput() {
        func key(_ w: Double, _ h: Double, _ ow: Double, _ oh: Double, _ fps: Double?) -> String? {
            PictureEffectSettings.learnedKey(for: .init(sourceWidth: w, sourceHeight: h, outputWidth: ow, outputHeight: oh, frameRate: fps))
        }
        #expect(key(720, 576, 1280, 720, 25) == "sd/std/2.5")
        #expect(key(1280, 720, 1920, 1080, 30) == "720/std/2.5")
        #expect(key(1920, 800, 2560, 1440, 60) == "1080/hfr/4.5")
        #expect(key(1920, 1080, 3840, 2160, 24) == "1080/std/9")
        #expect(key(3840, 2160, 5120, 2880, nil) == "uhd/std/big")
        #expect(key(1080, 1920, 1080, 1920, 24) == "1080/std/2.5", "portrait video uses its longer side")
        #expect(key(0, 1080, 3840, 2160, 24) == nil)
    }

    // MARK: Lifecycle

    @Test func closingOrSwitchingEngineCancelsEveryTimer() async {
        let rig = Rig()
        rig.host.media?.sourceURL = URL(string: "https://example.com/a.mp4")
        await rig.controller.fileDidOpen()
        #expect(rig.clock.pending > 0)
        rig.host.supportsEffects = false
        rig.host.playbackHandler?()
        await rig.controller.waitForIdle()
        #expect(rig.clock.pending == 0 && !rig.power.isObserving && rig.host.playbackHandler == nil)
        #expect(rig.controller.appliedPlan == nil)
    }

    @Test func aNewOpenResetsTheGuardAndTheCap() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        await rig.play(8, late: 5)
        #expect(rig.host.lastPlan?.level == 2)
        // One step-down is only noted; the next file starts at the top, steps down again, and now it is remembered.
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.level == 3)
        await rig.play(8, late: 5)
        #expect(rig.host.lastPlan?.level == 2)
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.level == 2 && rig.host.lastPlan?.reasons.contains(.learnedLimit) == true)
        // Without the remembered ceiling the per-file cap is gone: a new open starts at the top again.
        var settings = rig.controller.settings!
        settings.learnedCeilings = [:]
        rig.controller.apply(settings: settings)
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.level == 3)
    }

    // MARK: Custom mode and migration

    @Test func customModeNeverTouchesTheUsersShaders() async {
        let rig = Rig(mode: .custom)
        await rig.controller.fileDidOpen()
        rig.power.change { $0.lowPowerMode = true }
        rig.controller.outputSizeMayHaveChanged()
        rig.controller.noteDandanplayMatch(type: "tvseries", media: rig.host.media!.sourceURL!)
        await rig.clock.advance(by: 2, settling: rig.controller)
        #expect(rig.host.applied.isEmpty && rig.controller.shaderOverride == nil && rig.controller.plannedDeband == nil)
        #expect(rig.clock.pending == 0)
    }

    @Test func withoutSettingsTheControllerIsOff() async {
        let host = FakePictureEffectHost()
        let controller = PictureEffectController(host: host, power: FakePictureEffectPower(), scheduler: FakePictureEffectClock())
        await controller.fileDidOpen()
        #expect(host.applied.isEmpty && !controller.isControlling && controller.mode == .custom)
    }

    @Test func editingTheChainSwitchesToCustomAndReportsIt() async {
        let rig = Rig()
        var saved: [PictureEffectSettings] = []
        rig.controller.onSettingsChange = { saved.append($0) }
        await rig.controller.fileDidOpen()
        rig.controller.userEditedShaderChain()
        await rig.controller.waitForIdle()
        #expect(saved.last?.mode == .custom && !rig.controller.isControlling)
        #expect(rig.host.applied.last?.plan == nil, "the user's stacks are handed back")
        let count = saved.count
        rig.controller.userEditedShaderChain()
        #expect(saved.count == count, "already custom")
    }

    @Test func firstLaunchKeepsAnEnabledNonEmptyChainAsCustom() {
        func initial(_ pre: [String], _ preOn: Bool, _ post: [String], _ postOn: Bool, preset: String? = nil,
                     known: @escaping (String) -> Bool = { _ in true }) -> PictureEffectMode {
            PictureEffectSettings.initialMode(preShaders: pre, preEnabled: preOn, postShaders: post, postEnabled: postOn, presetID: preset, isAvailable: known)
        }
        #expect(initial(["fsrcnnx8"], true, [], true) == .custom)
        #expect(initial([], true, ["sharpen"], true) == .custom)
        #expect(initial([], true, ["x"], false) == .off, "a stack the user switched off stays off")
        #expect(initial([], true, [], true) == .smart)
        #expect(PictureEffectSettings().mode == .smart && !PictureEffectSettings().migrated)
        // Pinned value changed on purpose (review finding): a disabled non-empty stack used to start as smart.
        #expect(initial(["fsrcnnx8"], false, [], true) == .off, "a disabled stack is a choice not to use shaders")
        #expect(initial([], true, [], true, preset: MPVShaderLibrary.offPresetID) == .off, "the 'no shaders' preset stays off")
        #expect(initial(["fsrcnnx8"], true, [], true, preset: MPVShaderLibrary.offPresetID) == .custom, "an enabled chain wins over a stale preset id")
        // Removed shaders are not a chain.
        #expect(initial(["nnedi3N16", "krigBilateral"], true, [], true, known: { $0 == "fsrcnnx8" }) == .smart)
        #expect(initial(["nnedi3N16", "fsrcnnx8"], true, [], true, known: { $0 == "fsrcnnx8" }) == .custom)
        #expect(initial(["nnedi3N16"], false, [], true, known: { $0 == "fsrcnnx8" }) == .smart, "a disabled stack of removed shaders says nothing")
    }

    @Test func settingsDecodeFromOldFilesAndRoundTrip() throws {
        let empty = try JSONDecoder().decode(PictureEffectSettings.self, from: Data("{}".utf8))
        #expect(empty == PictureEffectSettings())
        let broken = try JSONDecoder().decode(PictureEffectSettings.self,
            from: Data(#"{"mode":"nonsense","learnedCeilings":{"a":2,"b":9},"limitOnBattery":false}"#.utf8))
        #expect(broken.mode == .smart && broken.learnedCeilings == ["a": 2] && broken.limitOnBattery == false)
        var settings = PictureEffectSettings()
        settings.mode = .sharp; settings.animeChain = .b; settings.sharpenLevel = .strong; settings.learnedCeilings = ["x": 1]; settings.migrated = true
        #expect(try JSONDecoder().decode(PictureEffectSettings.self, from: JSONEncoder().encode(settings)) == settings)
    }

    @Test func oldPreferenceFilesDecodeWithSmartSelectionNotYetMigrated() throws {
        let old = try JSONDecoder().decode(FlayerPreferences.self, from: Data(#"{"version":1,"videoQuality":"balanced"}"#.utf8))
        #expect(old.videoQuality == "balanced" && old.pictureEffects == PictureEffectSettings() && !old.pictureEffects.migrated)
        var current = FlayerPreferences()
        current.pictureEffects.mode = .anime
        #expect(try JSONDecoder().decode(FlayerPreferences.self, from: JSONEncoder().encode(current)).pictureEffects.mode == .anime)
    }
}
