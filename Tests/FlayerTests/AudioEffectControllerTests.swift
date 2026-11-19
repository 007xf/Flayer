import Foundation
import Testing
@testable import Flayer

/// The audio-effect controller against fakes: a fake player with a real filter chain behind it, a fake device source, a fake clock.
/// Nothing here touches mpv, CoreAudio or the real preferences.
@MainActor
@Suite("Audio effect controller")
struct AudioEffectControllerTests {
    private static func plan(_ r: AudioRig) throws -> AudioEffectPlan { try #require(r.controller.appliedPlan) }

    // MARK: Triggers: open, settings, engine, passthrough

    @Test func openAppliesThePlanOnceAndWritesChannelsAndDelay() async throws {
        let r = AudioRig(); await r.open()
        let plan = try Self.plan(r)
        #expect(r.host.applied.count == 1 && r.host.applied[0].changes.force)
        #expect(Set(r.host.labels) == Set(plan.instances.keys))
        for (label, graph) in plan.instances { #expect(r.host.graph(label) == graph) }
        #expect(r.host.channels == [.stereo])
        #expect(r.host.terms.last == AudioDelayTerms(deviceOffset: 0, filterLatency: 0))
        #expect(r.controller.statusLine == plan.statusLine)
        #expect(r.controller.availability == .normal)
    }

    @Test func aChangeThatLeavesThePlanAloneWritesNothing() async throws {
        let r = AudioRig(); await r.open()
        let writes = r.host.applied.count, channels = r.host.channels.count, terms = r.host.terms.count
        r.host.change { $0.audioTrack = "2" }              // another track, same layout: same plan
        await r.settled()
        #expect(r.host.applied.count == writes && r.host.channels.count == channels && r.host.terms.count == terms)
    }

    @Test func everyOpenWritesTheChainChannelsAndDelayAgain() async throws {
        let r = AudioRig(); await r.open()
        let terms = r.host.terms.count
        await r.open()
        #expect(r.host.applied.count == 2 && r.host.applied[1].changes.force)
        #expect(r.host.channels == [.stereo, .stereo], "a new file rebuilds mpv's chain from the property, so the request is written again")
        #expect(r.host.terms.count == terms + 1)
        let plan = try Self.plan(r)
        #expect(Set(r.host.labels) == Set(plan.instances.keys))
    }

    @Test func aModeChangeMovesOnlyWhatDiffers() async throws {
        let r = AudioRig(); await r.open()
        let before = try Self.plan(r).instances
        r.controller.setMode(.night); await r.settled()
        let after = try Self.plan(r).instances
        let change = try #require(r.host.applied.last).changes
        #expect(!change.force)
        #expect(change.graphs == after.filter { before[$0.key] != $0.value })
        #expect(Set(change.remove) == Set(before.keys.filter { after[$0] == nil }))
        #expect(before[.mi] != nil && after[.mi] != nil && change.graphs[.mi] == nil, "the unchanged meter is not touched")
        #expect(r.host.graph(.night) == after[.night] && after[.night] != nil)
    }

    @Test func aStrengthInsideNightReplacesOnlyTheNightInstance() async throws {
        let r = AudioRig(settings: { var s = AudioEffectSettings(); s.mode = .night; return s }()); await r.open()
        r.controller.setNightStrength(.strong); await r.settled()
        let change = try #require(r.host.applied.last).changes
        #expect(Set(change.graphs.keys) == [.night] && change.remove.isEmpty)
        #expect(r.controller.mode == .night && r.log.values.last?.mode == .night)
    }

    @Test func switchingToTheSystemEngineClearsTheChainAndBackRestoresIt() async throws {
        let r = AudioRig(); await r.open()
        r.host.change { $0.engine = .avfoundation }; await r.settled()
        #expect(r.host.resets >= 1 && r.host.labels.isEmpty)
        #expect(r.controller.availability == .avfoundation)
        #expect(r.controller.statusLine.contains("AVFoundation"))
        #expect(r.controller.appliedPlan?.unavailable == .avfoundation)
        r.host.change { $0.engine = .mpv }
        await r.open()
        #expect(!r.host.labels.isEmpty && r.controller.availability == .normal)
    }

    @Test func passthroughDropsEveryInstanceAndDoesNotWrite() async throws {
        let r = AudioRig(); await r.open()
        let writes = r.host.applied.count
        r.host.passthrough = true
        r.controller.audioSettingsDidChange(); await r.settled()
        #expect(r.host.applied.count == writes, "passthrough has no chain to write")
        #expect(r.host.labels.isEmpty && r.controller.availability == .passthrough)
        #expect(r.controller.statusLine == "音频直通已打开，声音原样交给外部解码器，音效不可用。")
        await r.clock.advance(by: 5, r.controller)
        #expect(r.host.meterReads == 0)
        r.host.passthrough = false
        r.controller.audioSettingsDidChange(); await r.settled()
        #expect(!r.host.labels.isEmpty && r.controller.availability == .normal)
    }

    @Test func theControllerIsInertUntilSettingsAreAttached() async throws {
        let r = AudioRig(attach: false)
        await r.open()
        #expect(r.host.applied.isEmpty && r.host.channels.isEmpty && r.host.terms.isEmpty && !r.host.observing)
        #expect(r.controller.appliedPlan == nil)
    }

    @Test func aRefusedGraphKeepsTheChainAndTheNextTriggerTriesAgain() async throws {
        let r = AudioRig()
        r.host.failNextApply = true
        await r.open()
        #expect(r.controller.applyFailed && r.host.labels.isEmpty)
        r.host.change { $0.audioTrack = "2" }; await r.settled()
        #expect(!r.controller.applyFailed && !r.host.labels.isEmpty)
    }

    @Test func theLegacyLoudnessOwnerFlagFollowsTheMigratedSettings() async throws {
        let r = AudioRig(attach: false)
        var settings = AudioEffectSettings(); settings.loudnessMigrated = true
        r.controller.apply(settings: settings)
        #expect(r.host.suppressed == true)
    }

    @Test func hintsReachTheFactsProvider() {
        let r = AudioRig()
        r.controller.noteMediaServerGenres(["Animation"], media: nil)
        #expect(r.host.genres == [["Animation"]])
    }

    // MARK: Triggers: device

    @Test func aSettledDeviceChangeReplansAndGivesOneNotice() async throws {
        let r = AudioRig(); await r.open()
        let before = try Self.plan(r).instances
        let terms = r.host.terms.count
        await r.switchDevice(to: AudioRig.airPods)
        let after = try Self.plan(r).instances
        #expect(after != before)
        #expect(r.controller.deviceRow?.deviceClass == .airPods)
        for (label, graph) in after { #expect(r.host.graph(label) == graph) }
        #expect(r.host.announced.count == 1)
        #expect(r.host.announced.first?.text.hasPrefix("已切换到 AirPods Pro") == true)
        #expect(r.host.announced.first?.text.contains("音效已按耳机调整") == true)
        #expect(r.host.announced.first?.symbol == "airpodspro")
        #expect(r.host.terms.count == terms + 1, "the delay is written again on a device switch")
        #expect(r.host.channels == [.stereo], "stereo on both devices: nothing to rewrite")
    }

    @Test func aDeviceThatEndsWhereItStartedChangesNothing() async throws {
        let r = AudioRig(); await r.open()
        let writes = r.host.applied.count
        r.source.current = AudioRig.airPods; r.source.emit(.defaultDeviceChanged)
        r.source.current = AudioRig.speakers; r.source.emit(.defaultDeviceChanged)
        #expect(await AudioTestSupport.wait(timeout: 60) { r.settle.waiting == 2 })
        r.settle.releaseAll()
        for _ in 0..<30 { await Task.yield() }
        await r.settled()
        #expect(r.host.applied.count == writes && r.host.announced.isEmpty)
    }

    @Test func aNoticeWaitsForPlaybackAndANewerChangeReplacesIt() async throws {
        let r = AudioRig(); await r.open(phase: .paused)
        await r.switchDevice(to: AudioRig.airPods)
        #expect(r.host.announced.isEmpty && r.controller.pendingNotice?.hasPrefix("已切换到 AirPods Pro") == true)
        await r.switchDevice(to: AudioRig.jack)
        #expect(r.host.announced.isEmpty && r.controller.pendingNotice?.hasPrefix("已切换到 Headphones") == true)
        r.host.change { $0.phase = .playing }
        #expect(r.host.announced.count == 1 && r.host.announced[0].text.hasPrefix("已切换到 Headphones"))
        #expect(r.controller.pendingNotice == nil)
    }

    @Test func noNoticeBeforeAnyMediaIsOpen() async throws {
        let r = AudioRig(); r.host.playback.hasMedia = false
        await r.switchDevice(to: AudioRig.airPods)
        #expect(r.host.announced.isEmpty && r.host.applied.isEmpty)
    }

    @Test func aDevicePickedInTheSettingsIsNotMovedByTheDefaultOutput() async throws {
        let r = AudioRig()
        r.source.byUID = ["uid-jack": AudioRig.jack]
        r.host.selectedOutputUID = "uid-jack"
        await r.open(AudioRig.stereo)
        #expect(r.controller.deviceRow?.uid == "uid-jack" && r.controller.deviceRow?.deviceClass == .wiredHeadphones)
        let chain = r.host.applied.count
        await r.switchDevice(to: AudioRig.airPods)
        #expect(r.host.announced.isEmpty && r.controller.deviceRow?.uid == "uid-jack" && r.host.applied.count == chain)
    }

    @Test func aRememberedClassComesBackWhenTheDeviceReturns() async throws {
        let r = AudioRig(); await r.open()
        await r.switchDevice(to: AudioRig.airPods)
        r.controller.setDeviceClass(.externalSpeakers); await r.settled()
        #expect(r.controller.deviceRow?.deviceClass == .externalSpeakers && r.controller.deviceRow?.classOverridden == true)
        await r.switchDevice(to: AudioRig.speakers)
        await r.switchDevice(to: AudioRig.airPods)
        #expect(r.controller.deviceRow?.deviceClass == .externalSpeakers)
        r.memory.removeAll(); await r.settled()
        #expect(r.controller.deviceRow?.deviceClass == .airPods && r.controller.deviceRow?.classOverridden == false)
    }

    // MARK: Triggers: stream facts

    @Test func anotherAudioTrackWithAnotherLayoutReplans() async throws {
        let r = AudioRig(); await r.open()
        #expect(r.host.graph(.dmx) != nil)
        r.host.content = AudioRig.stereo
        r.host.change { $0.audioTrack = "2"; $0.audioChannels = 2 }; await r.settled()
        #expect(r.host.graph(.dmx) == nil && r.controller.appliedInputs?.content.channelCount == 2)
    }

    @Test func aLayoutChangeInsideTheStreamReplans() async throws {
        let r = AudioRig(); await r.open(AudioRig.stereo)
        #expect(r.host.graph(.dmx) == nil)
        r.host.content = AudioRig.film51
        r.host.change { $0.audioChannels = 6 }; await r.settled()
        #expect(r.host.graph(.dmx) != nil)
    }

    @Test func noStreamInformationYetMeansWaitingThenAPlan() async throws {
        let r = AudioRig(); await r.open(AudioContentFacts(channelCount: 0))
        #expect(r.controller.availability == .waitingForSource && r.controller.statusLine == "等待片源信息")
        #expect(r.host.applied.isEmpty)
        #expect(r.host.terms.last != nil, "the device delay is right while waiting")
        #expect(r.clock.pending == 1)
        r.host.content = AudioRig.film51
        await r.clock.advance(by: 0.5, r.controller)
        #expect(r.controller.availability == .normal && !r.host.labels.isEmpty)
    }

    @Test func theWaitForStreamInformationBacksOffAndGivesUp() async throws {
        let r = AudioRig(); await r.open(AudioContentFacts(channelCount: 0))
        await r.clock.advance(by: 60, r.controller)
        #expect(r.clock.pending == 0 && r.controller.availability == .waitingForSource && r.host.applied.isEmpty)
    }

    // MARK: Loudness meter and the no-flap rule

    private func feed(_ r: AudioRig, _ values: [Double]) async {
        for value in values { r.host.sample = AudioMeterSample(shortTerm: value); await r.clock.advance(by: 1, r.controller) }
    }

    @Test func theMeterIsReadOncePerSecondWhilePlaying() async throws {
        let r = AudioRig(); await r.open(AudioRig.stereo)
        r.host.sample = AudioMeterSample(shortTerm: -23)
        await r.clock.advance(by: 5, r.controller)
        #expect(r.host.meterReads == 5)
        #expect(r.controller.loudnessReadout.shortTerm == -23)
    }

    @Test func theMeterIsNotReadWhilePausedAndResumesWhenPlayingAgain() async throws {
        let r = AudioRig(); await r.open(AudioRig.stereo, phase: .paused)
        r.host.sample = AudioMeterSample(shortTerm: -23)
        await r.clock.advance(by: 10, r.controller)
        #expect(r.host.meterReads == 0 && r.controller.loudnessReadout.isPaused)
        #expect(r.controller.hudLoudness == "暂停时不测量")
        r.host.change { $0.phase = .playing }
        await r.clock.advance(by: 3, r.controller)
        #expect(r.host.meterReads == 3)
        r.host.change { $0.phase = .paused }
        await r.clock.advance(by: 5, r.controller)
        #expect(r.host.meterReads == 3)
    }

    @Test func noMeterOnTheSystemEngineOrWithPassthrough() async throws {
        let r = AudioRig(); await r.open(AudioRig.stereo)
        r.host.sample = AudioMeterSample(shortTerm: -23)
        r.host.change { $0.engine = .avfoundation }; await r.settled()
        await r.clock.advance(by: 5, r.controller)
        #expect(r.host.meterReads == 0 && !r.controller.loudnessReadout.isVisible)
        let p = AudioRig(); await p.open(AudioRig.stereo)
        p.host.passthrough = true; p.controller.audioSettingsDidChange(); await p.settled()
        p.host.sample = AudioMeterSample(shortTerm: -23)
        await p.clock.advance(by: 5, p.controller)
        #expect(p.host.meterReads == 0 && !p.controller.loudnessReadout.isVisible && p.controller.hudLoudness == "—")
    }

    @Test func noMeterInOriginalMode() async throws {
        var settings = AudioEffectSettings(); settings.mode = .original
        let r = AudioRig(settings: settings); await r.open(AudioRig.stereo)
        r.host.sample = AudioMeterSample(shortTerm: -23)
        await r.clock.advance(by: 5, r.controller)
        #expect(r.host.meterReads == 0 && r.host.labels.isEmpty)
    }

    @Test func aJumpyLiveStreamMovesTheStrengthByCommandNotByRebuild() async throws {
        let r = AudioRig(); await r.open(AudioRig.liveStereo, live: true)
        let first = try #require(r.host.graph(.norm))
        let light = try Self.plan(r).loudness
        #expect(first.hasPrefix("dynaudnorm") && light == .light)
        let writes = r.host.applied.count
        await feed(r, (0..<12).map { $0 % 2 == 0 ? -40 : -20 })
        let plan = try Self.plan(r)
        #expect(plan.loudness == .strong && plan.jumpIsLarge && plan.statusLine.contains("快速音量平衡"))
        #expect(r.host.applied.count == writes, "the instance is not rewritten")
        #expect(r.host.graph(.norm) == first, "the chain text stays the text the filter was created with")
        let names = Set(r.host.commands.filter { $0.label == .norm }.map(\.command))
        #expect(names.isSuperset(of: ["framelen", "gausssize", "maxgain"]))
        #expect(r.host.commands.contains { $0.command == "framelen" && $0.argument == "150" })
    }

    @Test func aFailedCommandFallsBackToReplacingTheInstance() async throws {
        let r = AudioRig(); await r.open(AudioRig.liveStereo, live: true)
        r.host.failCommands = true
        await feed(r, (0..<12).map { $0 % 2 == 0 ? -40 : -20 })
        let strong = try #require(r.host.graph(.norm))
        #expect(strong.contains("f=150"), "replaced by the strong graph: \(strong)")
    }

    @Test func theLoudnessPlanDoesNotFlap() async throws {
        let r = AudioRig(); await r.open(AudioRig.liveStereo, live: true)
        var flips: [(time: TimeInterval, large: Bool)] = [(r.clock.now, false)]    // the baseline is not a flip
        r.controller.onStateChange = { if let large = r.controller.appliedPlan?.jumpIsLarge, flips.last?.large != large { flips.append((r.clock.now, large)) } }
        // Six seconds of big jumps, six of calm, over and over: the verdict may only change as often as the dwell allows.
        for round in 0..<10 {
            await feed(r, (0..<6).map { round % 2 == 0 ? ($0 % 2 == 0 ? -40 : -20) : -25 })
        }
        let times = flips.dropFirst().map(\.time)
        #expect(!times.isEmpty, "the jumps must have been noticed at all")
        for pair in zip(times, times.dropFirst()) { #expect(pair.1 - pair.0 >= AudioEffectController.flipDwell - 0.001, "flipped twice within \(pair.1 - pair.0) s") }
        #expect(flips.count - 1 <= 4)
    }

    @Test func aSpreadBetweenTheThresholdsKeepsTheVerdict() async throws {
        let r = AudioRig(); await r.open(AudioRig.liveStereo, live: true)
        await feed(r, (0..<12).map { $0 % 2 == 0 ? -40 : -20 })
        #expect(r.controller.appliedPlan?.jumpIsLarge == true)
        let commands = r.host.commands.count
        await feed(r, (0..<40).map { $0 % 2 == 0 ? -30 : -23 })    // spread 7: between leave (6) and enter (9)
        #expect(r.controller.appliedPlan?.jumpIsLarge == true && r.host.commands.count == commands)
    }

    @Test func aStatefulInstanceIsNeverRemovedDuringLivePlayback() async throws {
        let r = AudioRig(); await r.open(AudioRig.liveStereo, live: true)
        #expect(r.host.chain[.mi] != nil && r.host.chain[.norm] != nil)
        r.controller.setMode(.original); await r.settled()
        let change = try #require(r.host.applied.last)
        #expect(change.live && change.changes.remove.contains(.mi) && !change.changes.remove.contains(.norm))
        #expect(r.host.chain[.mi]?.bypassed == true, "the meter is bypassed, not removed")
        #expect(r.host.chain[.norm] != nil, "the running normaliser stays in the chain")
        #expect(r.host.commands.contains { $0.label == .norm && $0.command == "enable" && $0.argument == "0" })
        r.controller.setMode(.smart); await r.settled()
        #expect(r.host.chain[.mi]?.bypassed == false)
        #expect(r.host.commands.contains { $0.label == .norm && $0.command == "enable" && $0.argument == "1" })
    }

    @Test func ifTheDisableCommandFailsALiveNormaliserIsBypassedNotRemoved() async throws {
        let r = AudioRig(); await r.open(AudioRig.liveStereo, live: true)
        r.host.failCommands = true
        r.controller.setMode(.night); await r.settled()
        #expect(r.host.chain[.norm]?.bypassed == true)
    }

    @Test func aFileChangesTheStrengthByReplacingTheInstance() async throws {
        let r = AudioRig(); await r.open(AudioRig.stereo)
        r.controller.setLoudnessChoice(.strong); await r.settled()
        let change = try #require(r.host.applied.last).changes
        #expect(change.graphs[.norm]?.contains("f=150") == true && r.host.commands.isEmpty)
    }

    @Test func preciseOnALiveStreamFallsBackToStrong() async throws {
        var settings = AudioEffectSettings(); settings.loudness = .precise
        let r = AudioRig(settings: settings); await r.open(AudioRig.liveStereo, live: true)
        #expect(r.host.graph(.norm)?.hasPrefix("dynaudnorm") == true)
        #expect(r.controller.statusLine.contains("直播不能提前分析"))
        let f = AudioRig(settings: settings); await f.open(AudioRig.stereo)
        #expect(f.host.graph(.norm)?.hasPrefix("loudnorm") == true)
    }

    // MARK: Delay

    @Test func theDelayIsWrittenOnEveryKindOfOpen() async throws {
        let r = AudioRig(); r.memory.setDelayOffset(0.05, uid: "uid-speakers", name: "MacBook Speakers")
        await r.open(AudioRig.stereo)
        var counts = [r.host.terms.count]
        await r.open(AudioContentFacts(channelCount: 2, layoutName: "stereo", isOnlineVideo: true)); counts.append(r.host.terms.count)
        await r.open(AudioRig.liveStereo, live: true); counts.append(r.host.terms.count)
        #expect(counts[1] == counts[0] + 1 && counts[2] == counts[1] + 1)
        #expect(r.host.terms.last?.shift == 0.05)
    }

    @Test func aDeviceSwitchWritesTheOffsetOfTheNewDevice() async throws {
        let r = AudioRig(); r.memory.setDelayOffset(0.12, uid: "uid-airpods", name: "AirPods Pro")
        await r.open(AudioRig.stereo)
        await r.switchDevice(to: AudioRig.airPods)
        #expect(r.host.terms.last?.deviceOffset == 0.12)
        await r.switchDevice(to: AudioRig.speakers)
        #expect(r.host.terms.last?.deviceOffset == 0)
    }

    @Test func airPlayGetsNoOffset() async throws {
        let r = AudioRig(device: AudioRig.airPlay); r.memory.setDelayOffset(0.2, uid: "uid-airplay", name: "Living Room")
        await r.open(AudioRig.stereo)
        #expect(r.host.terms.last?.deviceOffset == 0 && r.controller.deviceRow?.delayOffset == 0)
    }

    @Test func aDeviceDelayEditWritesTheLedgerAndNeverSwitchesTheMode() async throws {
        let r = AudioRig(); await r.open(AudioRig.stereo)
        r.controller.setDeviceDelay(0.08); await r.settled()
        #expect(r.host.terms.last?.deviceOffset == 0.08 && r.controller.mode == .smart && r.log.values.isEmpty)
        #expect(r.controller.hudDeviceDelay == "设备延迟 +0.08 s")
    }

    @Test func theFilterShiftOfAPlanIsTheLatencyTermOfTheLedger() throws {
        let r = AudioRig()
        var plan = AudioEffectPolicy.plan(AudioEffectInputs(content: .stereo))
        #expect(AudioEffectController.filterLatency(of: plan) == 0, "the default recipes add no shift")
        plan.delayTerms = [AudioDelayTerm(label: .dev, seconds: 0.03), AudioDelayTerm(label: .eq, seconds: 0.01)]
        let latency = AudioEffectController.filterLatency(of: plan)
        #expect(abs(latency - 0.04) < 1e-9)
        #expect(AudioDelayTerms(deviceOffset: 0.1, filterLatency: latency).shift == 0.06)
        _ = r
    }

    // MARK: Manual edits

    @Test func editingADimensionInSmartSwitchesToCustomSeededWithThePlan() async throws {
        let r = AudioRig(device: AudioRig.airPods); await r.open(AudioRig.stereo)
        let seed = try Self.plan(r).customSeed
        r.controller.editEffect { $0.taste = .warm }; await r.settled()
        let stored = try #require(r.log.values.last)
        var expected = seed; expected.taste = .warm
        #expect(stored.mode == .custom && stored.custom == expected && r.controller.mode == .custom)
        #expect(r.host.graph(.eq) != nil)
    }

    @Test func strengthEditsInsideNightAndVoiceDoNotSwitchTheMode() async throws {
        let r = AudioRig(); await r.open(AudioRig.stereo)
        r.controller.setMode(.night); r.controller.setNightStrength(.light)
        #expect(r.controller.mode == .night)
        r.controller.setMode(.voice); r.controller.setVoiceStrength(.strong)
        #expect(r.controller.mode == .voice && r.controller.settings?.voiceStrength == .strong)
    }

    @Test func deviceClassAndSurroundEditsNeverSwitchTheMode() async throws {
        let r = AudioRig(); await r.open(AudioRig.film51)
        let before = try Self.plan(r).instances
        r.controller.setDeviceClass(.wiredHeadphones); await r.settled()
        #expect(r.controller.mode == .smart && r.controller.deviceRow?.deviceClass == .wiredHeadphones)
        let changed = try Self.plan(r).instances
        #expect(changed != before)
        r.controller.setDeviceSurround(false); await r.settled()
        #expect(r.controller.mode == .smart && r.log.values.isEmpty)
    }

    @Test func theUsersOwnOutputLayoutIsNotOverridden() async throws {
        let r = AudioRig(); r.host.userChannelsAutomatic = false
        await r.open()
        #expect(r.host.channels.isEmpty)
        r.host.userChannelsAutomatic = true
        r.controller.advancedAudioDidApply(); await r.settled()
        #expect(r.host.channels == [.stereo])
    }

    @Test func anAdvancedAudioWriteIsFollowedByTheControllersOwnChannelRequest() async throws {
        let r = AudioRig(); await r.open()
        r.controller.advancedAudioDidApply(); await r.settled()
        #expect(r.host.channels == [.stereo, .stereo])
    }

    // MARK: Lifecycle and the published state

    @Test func closingTheMediaClearsTheStateAndStopsTheMeter() async throws {
        let r = AudioRig(); await r.open(AudioRig.stereo)
        r.host.sample = AudioMeterSample(shortTerm: -23)
        r.host.change { $0.hasMedia = false; $0.phase = .idle }; await r.settled()
        #expect(r.controller.availability == .noMedia && r.controller.appliedPlan == nil && r.controller.statusLine == "等待片源信息")
        await r.clock.advance(by: 5, r.controller)
        #expect(r.host.meterReads == 0 && !r.controller.loudnessReadout.isVisible)
    }

    @Test func stoppingRemovesTheDeviceListener() async throws {
        let r = AudioRig()
        #expect(r.source.isListening)
        r.controller.stop()
        #expect(!r.source.isListening)
    }

    @Test func theDeviceRowAndTheReadoutsSayWhatTheUIShows() async throws {
        let r = AudioRig(device: AudioRig.airPods); r.memory.setDelayOffset(0.12, uid: "uid-airpods", name: "AirPods Pro")
        await r.open(AudioRig.stereo)
        let row = try #require(r.controller.deviceRow)
        #expect(row.deviceClass == .airPods && row.recognised && row.symbol == "airpodspro")
        #expect(row.caption == "蓝牙\u{00A0}· 识别为 AirPods\u{00A0}· 设备延迟 +0.12 秒", "got: \(row.caption)")
        #expect(r.controller.hudEffect?.hasPrefix("智能 · ") == true && r.controller.hudEffect?.contains("AirPods Pro（蓝牙）") == true)
        // The meter: a level in the middle of the window reads 适中; the HUD row carries value, target and spread.
        for value in [-18.0, -18.5, -17.5, -18.2, -18.0, -18.4] { r.host.sample = AudioMeterSample(shortTerm: value); await r.clock.advance(by: 1, r.controller) }
        let readout = r.controller.loudnessReadout
        #expect(readout.isVisible && readout.levelWord == "适中" && !readout.showsJumpChip && !readout.isPaused)
        #expect(r.controller.hudLoudness.hasPrefix("-18.4 LUFS（短时）"))
    }

    @Test func anUnrecognisedDeviceIsSaidSo() async throws {
        let device = AudioDeviceReading.fake("uid-x", "Thing", .bluetooth)
        let r = AudioRig(device: device); await r.open(AudioRig.stereo)
        let row = try #require(r.controller.deviceRow)
        #expect(!row.recognised && row.caption.contains("没认出类型"))
        #expect(r.controller.statusLine.contains("没认出这台设备"))
    }
}
