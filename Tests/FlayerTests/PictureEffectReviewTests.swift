import Foundation
import Observation
import Testing
@testable import Flayer

/// Regression tests for the review of the smart picture-effect work.
@Suite("Picture effect review findings")
@MainActor
struct PictureEffectReviewTests {
    typealias Rig = PictureEffectControllerTests.Rig

    // MARK: Policy

    @Test func mpvCodecDescriptionsGetTheEfficiencyFactor() {
        for (name, factor) in [("H.265 / HEVC (High Efficiency Video Coding)", 0.5), ("Google VP9", 0.5),
                               ("AV1 (Alliance for Open Media Video 1)", 0.5), ("H.264 / AVC / MPEG-4 AVC / MPEG-4 part 10", 1.0),
                               ("hevc", 0.5), ("vp09", 0.5), ("av01", 0.5), ("h264", 1.0), (nil, 1.0)] as [(String?, Double)] {
            #expect(PictureEffectPolicy.codecFactor(name) == factor, "\(name ?? "nil")")
        }
        // 0.060 bits per pixel: clean for HEVC (limit 0.035), compressed for H.264 (0.07).
        func plan(_ codec: String) -> PictureEffectPlan? {
            PictureEffectPolicy.plan(PictureEffectPolicyTests.uhd { $0.codec = codec; $0.bitrate = PictureEffectPolicyTests.bitrate(bpp: 0.060) })
        }
        #expect(plan("H.265 / HEVC (High Efficiency Video Coding)")?.shaders == ["fsrcnnx8"])
        #expect(plan("H.265 / HEVC (High Efficiency Video Coding)")?.options.deband == false)
        #expect(plan("H.264 / AVC / MPEG-4 AVC / MPEG-4 part 10")?.shaders == [])
        #expect(plan("H.264 / AVC / MPEG-4 AVC / MPEG-4 part 10")?.reasons.contains(.compressedSource) == true)
    }

    @Test func bitsPerPixelCountTheCodedPixelsNotTheDisplaySize() {
        // 640x360 with a 2:1 pixel aspect displays as 1280x360; 0.08 bits per pixel coded is clean.
        var i = PictureEffectInputs(sourceWidth: 1280, sourceHeight: 360, outputWidth: 2560, outputHeight: 720, frameRate: 24)
        i.bitrate = 0.08 * 640 * 360 * 24
        #expect(PictureEffectPolicy.sourceQuality(i) == .compressed, "display size only: halved")
        i.codedWidth = 640; i.codedHeight = 360
        #expect(PictureEffectPolicy.sourceQuality(i) == .clean)
        i.codedWidth = 0
        #expect(PictureEffectPolicy.sourceQuality(i) == .compressed, "an unusable coded size falls back to the display size")
    }

    @Test func downscalingIsNotCalledNearOriginalSize() throws {
        let down = try #require(PictureEffectPolicy.plan(PictureEffectPolicyTests.uhd { $0.sourceWidth = 3840; $0.sourceHeight = 2160; $0.outputWidth = 1920; $0.outputHeight = 1080 }))
        #expect(down.reasons.contains(.downscaling) && !down.reasons.contains(.noUpscaleNeeded))
        #expect(!down.explanation.contains(FL("画面接近原始大小")) && down.explanation.contains(FL("画面被缩小显示")))
        let near = try #require(PictureEffectPolicy.plan(PictureEffectPolicyTests.scaled(1100)))
        #expect(near.reasons.contains(.noUpscaleNeeded) && near.explanation.contains(FL("画面接近原始大小")))
        let edge = try #require(PictureEffectPolicy.plan(PictureEffectPolicyTests.scaled(950)))
        #expect(edge.reasons.contains(.noUpscaleNeeded), "0.95 itself is still near 1:1")
        let below = try #require(PictureEffectPolicy.plan(PictureEffectPolicyTests.scaled(949)))
        #expect(below.reasons.contains(.downscaling))
    }

    @Test func learnedKeysKeepAnimeMaterialApartFromLiveAction() {
        var live = PictureEffectInputs(sourceWidth: 1920, sourceHeight: 1080, outputWidth: 3840, outputHeight: 2160, frameRate: 30)
        #expect(PictureEffectSettings.learnedKey(for: live) == "1080/std/9")
        var anime = live; anime.animeHint = .likely
        #expect(PictureEffectSettings.learnedKey(for: anime) == "1080/std/9/anime")
        anime.animeHint = .none; anime.mode = .anime
        #expect(PictureEffectSettings.learnedKey(for: anime) == "1080/std/9/anime")
        live.mode = .balanced; live.animeHint = .likely
        #expect(PictureEffectSettings.learnedKey(for: live) == "1080/std/9", "balanced ignores the anime hint")
    }

    // MARK: Controller

    @Test func theStreamsOwnBitrateBeatsTheWholeFileEstimate() async {
        // 233 MB over 600 s is 3.1 Mbit/s for the whole file (audio included): 0.09 bits per pixel at 1600x900, clean.
        // The video stream alone is 2.0 Mbit/s, 0.058 bits per pixel: compressed.
        let rig = Rig()
        rig.host.media?.fileSize = 233_000_000
        rig.host.numbers["current-tracks/video/demux-bitrate"] = 2_000_000
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.shaders == [] && rig.host.lastPlan?.reasons.contains(.compressedSource) == true)
        let estimate = Rig()
        estimate.host.media?.fileSize = 233_000_000
        await estimate.controller.fileDidOpen()
        #expect(estimate.host.lastPlan?.shaders == ["fsrcnnx8"], "without a stream rate the estimate is the last resort")
    }

    @Test func theBitrateProbesReadTheTrackRateAndReplanOnce() async {
        let rig = Rig()
        rig.host.media?.fileSize = 233_000_000
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.shaders == ["fsrcnnx8"])
        rig.host.numbers["current-tracks/video/demux-bitrate"] = 2_000_000
        await rig.clock.advance(by: 4, settling: rig.controller)
        #expect(rig.host.lastPlan?.shaders == [] && rig.host.lastPlan?.reasons.contains(.compressedSource) == true)
    }

    @Test func codedSizeReachesThePolicy() async {
        let rig = Rig()
        rig.host.numbers["dwidth"] = 1280; rig.host.numbers["dheight"] = 360
        rig.host.numbers["width"] = 640; rig.host.numbers["height"] = 360
        rig.host.numbers["current-tracks/video/demux-bitrate"] = 0.08 * 640 * 360 * 24
        rig.host.output = (2560, 720)
        await rig.controller.fileDidOpen()
        #expect(rig.controller.appliedInputs?.codedWidth == 640)
        #expect(rig.host.lastPlan?.reasons.contains(.compressedSource) == false)
    }

    @Test func aFailingChainFallsThroughEveryRungToABuiltInPlan() async {
        let rig = Rig()
        let url = URL(fileURLWithPath: "/media/clip.mkv")
        rig.controller.noteDandanplayMatch(type: "tvseries", media: url)
        let failing = MPVShaderLibrary.animeChainIDs(.c) + ["fsrcnnx8", "ravuLiteR3", "ssimSuperRes"]
        rig.host.failures = failing.map { .init(id: $0, reason: "unreadable") }
        await rig.controller.fileDidOpen()
        // Anime chain, then fsrcnnx8, then ravuLiteR3 fail in turn: four plans are needed to reach one without shaders.
        #expect(rig.host.applied.count == 4)
        #expect(rig.controller.appliedPlan?.shaders == [] && rig.host.lastPlan?.shaders == [])
        #expect(rig.controller.shaderOverride?.ids == [])
    }

    @Test func reenteringTheEngineRewritesShadersAnotherCommandCleared() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        #expect(rig.host.shaderApplications == 1)
        rig.host.supportsEffects = false
        rig.host.playbackHandler?()                      // the engine left mpv
        #expect(rig.controller.appliedPlan == nil)
        rig.host.supportsEffects = true
        await rig.controller.fileDidOpen()               // the same core is back: its shader list may have been emptied meanwhile
        #expect(rig.host.shaderApplications == 2 && rig.host.lastPlan?.shaders == ["fsrcnnx8"])
    }

    @Test func resizingKeepsTheGuardQuiet() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        // The window is dragged for 30 s: every second a new size, late frames the whole time.
        for _ in 0..<30 { rig.controller.outputSizeMayHaveChanged(); await rig.play(1, late: 3) }
        #expect(rig.host.lastPlan?.level == 3 && rig.host.notices.isEmpty && rig.controller.settings?.learnedCeilings.isEmpty == true)
        // The same lateness on a still window does step down.
        await rig.play(20, late: 3)
        #expect((rig.host.lastPlan?.level ?? 3) < 3 && rig.host.notices.count == 1)
    }

    @Test func aDisturbanceRestartsTheQuietPeriod() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        for _ in 0..<30 { rig.controller.noteDisturbance(); await rig.play(1, late: 3) }
        #expect(rig.host.lastPlan?.level == 3 && rig.host.notices.isEmpty)
    }

    @Test func aStreamWithoutAFrameRateIsNotJudged() async {
        let rig = Rig()
        rig.host.media?.frameRate = nil; rig.host.numbers["container-fps"] = nil
        await rig.controller.fileDidOpen()
        await rig.play(40, late: 3)
        #expect(rig.host.lastPlan?.level == 3 && rig.host.notices.isEmpty, "no rate, no verdict")
        // With the measured rate the same lateness (15 of 120 expected) is a verdict.
        let measured = Rig()
        measured.host.media?.frameRate = nil; measured.host.numbers["container-fps"] = nil
        measured.host.numbers["estimated-vf-fps"] = 24
        await measured.controller.fileDidOpen()
        await measured.play(40, late: 3)
        #expect(measured.host.lastPlan?.level == 1)
        // At 60 fps a real stream needs 15 late frames in 5 s: 3 a second is exactly 5 %, not more.
        let fast = Rig()
        fast.host.media?.frameRate = nil; fast.host.numbers["container-fps"] = nil
        fast.host.numbers["estimated-vf-fps"] = 60
        await fast.controller.fileDidOpen()
        await fast.play(40, late: 3)
        #expect(fast.host.lastPlan?.level == 3)
    }

    @Test func aFileGetsOneNoticeEvenWhenItStepsDownTwice() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        await rig.play(40, late: 3)
        #expect(rig.host.lastPlan?.level == 1 && rig.host.notices == [FL("画面效果已自动降一档：渲染跟不上")])
        // The next file may tell again.
        rig.host.playback.position = 0
        await rig.controller.fileDidOpen()
        rig.host.numbers["frame-drop-count"] = 0
        #expect(rig.host.notices.count == 1)
    }

    @Test func powerNotificationsThatChangeNothingDoNotReplan() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        let reads = rig.host.reads.count
        rig.power.change { _ in }                          // a battery percentage tick: same state
        await rig.controller.waitForIdle()
        #expect(rig.host.reads.count == reads)
        rig.power.change { $0.lowPowerMode = true }
        await rig.controller.waitForIdle()
        #expect(rig.host.reads.count > reads && rig.host.lastPlan?.level == 1)
    }

    @Test func clearingRememberedCeilingsDoesNotLiftThePlayingFilesCap() async {
        let rig = Rig()
        await rig.controller.fileDidOpen()
        await rig.play(40, late: 3)
        #expect(rig.host.lastPlan?.level == 1 && rig.controller.settings?.learnedCeilings.isEmpty == false)
        rig.controller.clearLearnedCeilings()
        await rig.controller.waitForIdle()
        #expect(rig.controller.settings?.learnedCeilings.isEmpty == true)
        #expect(rig.controller.appliedPlan?.level == 1, "the file does not step back up to the plan that just failed")
    }

    @Test func aStepDownOnAnimeDoesNotCapLiveActionOfTheSameClass() async {
        let rig = Rig()
        let url = URL(fileURLWithPath: "/media/clip.mkv")
        rig.controller.noteDandanplayMatch(type: "tvseries", media: url)
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.level == 3 && rig.host.lastPlan?.reasons.contains(.animeContent) == true)
        await rig.play(40, late: 3)
        #expect(rig.host.lastPlan?.level == 1)
        // The first step-down is only noted; a second anime file of the class confirms it.
        #expect(rig.controller.settings?.learnedCeilings.isEmpty == true)
        #expect(rig.controller.settings?.pendingCeilings.keys.allSatisfy { $0.hasSuffix("/anime") } == true)
        rig.host.playback.position = 0
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.level == 3)
        await rig.play(40, late: 3)
        let keys = Array(rig.controller.settings?.learnedCeilings.keys ?? [:].keys)
        #expect(!keys.isEmpty && keys.allSatisfy { $0.hasSuffix("/anime") })
        #expect(rig.controller.settings?.pendingCeilings.isEmpty == true)
        // A live-action file of the same class starts at the top of its own ladder.
        rig.host.media?.sourceURL = URL(fileURLWithPath: "/media/film.mkv")
        rig.host.playback.position = 0
        await rig.controller.fileDidOpen()
        #expect(rig.host.lastPlan?.shaders == ["fsrcnnx8"] && rig.host.lastPlan?.level == 3)
    }

    // MARK: Observation

    @MainActor final class Observed: Observable {
        private let registrar = ObservationRegistrar()
        private var stored = 0
        var value: Int {
            get { registrar.access(self, keyPath: \.value); return stored }
            set { registrar.withMutation(of: self, keyPath: \.value) { stored = newValue } }
        }
    }

    @Test func observationChainsDoNotAccumulateAcrossOpens() async throws {
        let subject = Observed()
        let tracker = ObservationTracker()
        var calls = [Int](repeating: 0, count: 6)
        for open in 0..<6 {
            tracker.stop()                                   // what fileDidOpen does
            tracker.start(reading: { _ = subject.value }) { calls[open] += 1 }
        }
        subject.value += 1
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(calls == [0, 0, 0, 0, 0, 1], "only the live registration answers, once")
        subject.value += 1
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(calls == [0, 0, 0, 0, 0, 2])
        tracker.stop()
        subject.value += 1
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(calls == [0, 0, 0, 0, 0, 2] && !tracker.isActive)
    }

    // MARK: Video service

    @Test func aDroppedShaderIsAnnouncedOncePerRunNotOncePerFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-review-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = try #require(UserDefaults(suiteName: "flayer.review." + UUID().uuidString))
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")), commandDefaults: defaults)
        // A cache folder that is a regular file: shaders with adjusted tunables cannot be written and fail to load.
        let blocked = folder.appendingPathComponent("cache")
        try Data().write(to: blocked)
        let service = FlayerVideoCommandService(coordinator: c, defaults: defaults, shaderCacheRoot: blocked)
        c.commandRuntime?.videoService = service
        var told: [String] = []
        c.commandRuntime?.messageHandler = { told.append($0) }

        func controller(mode: PictureEffectMode) async -> PictureEffectController {
            let controller = PictureEffectController(host: FakePictureEffectHost(), power: FakePictureEffectPower(), scheduler: FakePictureEffectClock())
            var settings = PictureEffectSettings(); settings.migrated = true; settings.mode = mode
            controller.apply(settings: settings)
            await controller.fileDidOpen()
            return controller
        }
        let sharp = await controller(mode: .sharp), smart = await controller(mode: .smart)
        service.pictureEffects = sharp
        service.refreshShaderStacks()
        #expect(told.count == 1 && service.shaderFailures.map(\.id) == ["sharpenComplexOutput"])
        service.pictureEffects = smart
        service.refreshShaderStacks()                         // the next file's plan has no sharpener: failures clear
        #expect(service.shaderFailures.isEmpty)
        service.pictureEffects = sharp
        service.refreshShaderStacks()                         // and the one after picks it again
        #expect(service.shaderFailures.count == 1 && told.count == 1, "no second notice for a shader the user never chose")
        await c.shutdown(); c.library.close()
    }
}
