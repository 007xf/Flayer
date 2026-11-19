import Foundation
import Testing
@testable import Flayer

/// The controller's side of the surround stage, with fakes: the system-spatial switch withholds the app's surround, and a surround
/// graph the runtime refuses is given up once and the plan is made again without it.
@MainActor
@Suite("Audio surround and the controller")
struct AudioSurroundControllerTests {
    private static let sofa = AudioSurroundProvider.sofalizer(sofaPath: "/data/a.sofa")

    private func rig(device: AudioDeviceReading = AudioRig.jack, settings: AudioEffectSettings = AudioEffectSettings(),
                     provider: AudioSurroundProvider = AudioSurroundControllerTests.sofa) -> AudioRig {
        let r = AudioRig(device: device, settings: settings)
        r.surround.provider = provider
        return r
    }

    // MARK: System-spatial switch

    @Test func theSwitchWithholdsTheAppsSurroundOnTheMPVLineToo() async throws {
        let r = rig()
        await r.open()
        #expect(r.host.labels.contains(.sur), "headphones, 5.1, a provider: surround")
        var settings = AudioEffectSettings(); settings.allowSystemSpatial = true
        r.controller.apply(settings: settings); await r.settled()
        #expect(!r.host.labels.contains(.sur) && r.host.labels.contains(.dmx), "the downmix takes its place")
        #expect(r.controller.appliedPlan?.surround == .blocked(.systemSpatial))
        settings.allowSystemSpatial = false
        r.controller.apply(settings: settings); await r.settled()
        #expect(r.host.labels.contains(.sur) && !r.host.labels.contains(.dmx), "switched off again: surround is back")
    }

    @Test func theSwitchAtLaunchMeansNoSurroundFromTheFirstFile() async throws {
        var settings = AudioEffectSettings(); settings.allowSystemSpatial = true
        let r = rig(settings: settings)
        await r.open()
        #expect(!r.host.labels.contains(.sur))
        #expect(r.controller.appliedPlan?.statusLine.contains("耳机环绕") == false, "the status line does not claim a surround it does not run")
    }

    @Test func theSwitchDoesNotBlockTheOtherEffects() async throws {
        var settings = AudioEffectSettings(); settings.allowSystemSpatial = true; settings.loudness = .light
        let r = rig(settings: settings)
        await r.open()
        #expect(r.host.labels.contains(.norm) && r.host.labels.contains(.lim) && r.host.labels.contains(.dmx))
    }

    // MARK: A refused graph

    @Test func aRefusedSurroundIsGivenUpOnceAndThePlanIsMadeAgainWithoutIt() async throws {
        let r = rig()
        r.host.failNextApply = true
        await r.open()
        #expect(r.surround.refusals == 1 && r.surround.provider == .unavailable)
        #expect(!r.controller.applyFailed, "the second write took")
        #expect(r.host.applied.count == 2, "one failed write, one without the instance")
        #expect(!r.host.labels.contains(.sur) && r.host.labels.contains(.dmx), "dialogue-first downmix instead: \(r.host.labels)")
        let status = try #require(r.controller.appliedPlan?.statusLine)
        #expect(status.contains("耳机环绕不可用") && status.contains("对白优先的立体声"), "\(status)")
        #expect(r.host.applied[0].changes.graphs[.sur] != nil && r.host.applied[1].changes.graphs[.sur] == nil)
    }

    @Test func theGivenUpProviderStaysGivenUpForTheNextFiles() async throws {
        let r = rig()
        r.host.failNextApply = true
        await r.open()
        let writes = r.host.applied.count
        await r.open(); await r.open()
        #expect(r.surround.refusals == 1, "no later write carried the graph, so nothing could be refused again")
        #expect(r.host.applied.dropFirst(writes).allSatisfy { $0.changes.graphs[.sur] == nil })
    }

    @Test func aFailureWithoutASurroundInstanceDoesNotGiveTheProviderUp() async throws {
        let r = rig(device: AudioRig.speakers)
        r.host.failNextApply = true
        await r.open()
        #expect(r.surround.refusals == 0 && r.surround.provider == Self.sofa)
        #expect(r.controller.applyFailed)
    }

    // MARK: The dry run

    @Test func theGraphIsDryRunBeforeItIsWrittenWithTheLayoutAndRateOfTheStream() async throws {
        let r = rig()
        await r.open()
        #expect(r.surround.preflights.count == 1)
        #expect(r.surround.preflights.first?.channels == 6 && r.surround.preflights.first?.sampleRate == 48000)
        #expect(r.surround.preflights.first?.graph == r.host.graph(.sur), "the graph that was tried is the graph that was written")
    }

    @Test func aGraphThatFailsTheDryRunIsNeverWrittenAndThePlanFallsBackToTheDownmix() async throws {
        let r = rig()
        r.surround.preflightPasses = false
        await r.open()
        #expect(r.surround.refusals == 1 && r.surround.provider == .unavailable)
        #expect(r.host.applied.allSatisfy { $0.changes.graphs[.sur] == nil }, "no write ever carried the graph")
        #expect(!r.host.labels.contains(.sur) && r.host.labels.contains(.dmx))
        let status = try #require(r.controller.appliedPlan?.statusLine)
        #expect(status.contains("耳机环绕不可用") && status.contains("对白优先的立体声"), "\(status)")
        #expect(!r.controller.applyFailed)
    }

    @Test func aDryRunThatCouldNotRunLeavesTheInstanceOutOnlyForThatPlan() async throws {
        let r = rig()
        r.surround.preflightCouldNotRun = true
        await r.open()
        #expect(r.surround.refusals == 0, "a missing helper is not a refusal")
        #expect(r.host.applied.allSatisfy { $0.changes.graphs[.sur] == nil } && r.host.labels.contains(.dmx))
        // The next file tries again, and now the helper answers.
        let provider = r.surround.provider
        r.surround.preflightCouldNotRun = false
        await r.open()
        #expect(r.surround.provider == provider && r.host.labels.contains(.sur), "the provider was kept and the graph is used")
    }

    @Test func plansWithoutSurroundDoNotRunTheDryRun() async throws {
        let r = rig(device: AudioRig.speakers)
        await r.open()
        #expect(r.surround.preflights.isEmpty)
        let stereo = rig()
        await stereo.open(AudioRig.stereo)
        #expect(stereo.surround.preflights.isEmpty)
    }
}
