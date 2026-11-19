import Foundation
import Testing
@testable import Flayer

/// Rules that must hold for every combination of inputs: a layer may only make the result more conservative,
/// and the two layers never fight.
@Suite("Audio effect policy invariants")
struct AudioEffectPolicyInvariantTests {
    private typealias T = AudioEffectPolicyTests

    private static let devices: [AudioDeviceFacts?] = [nil, T.speakers, T.wired, T.airPods, T.bluetooth, T.hdmi, T.hdmiStereo, T.usb, T.usbMulti, T.airPlay, T.unknown]
    private static let providers: [AudioSurroundProvider] = [T.sofa, .unavailable]

    /// Every combination of the inputs that matter, planned once and shared by the tests of this suite.
    private static let all: [(AudioEffectInputs, AudioEffectPlan)] = {
        var result: [(AudioEffectInputs, AudioEffectPlan)] = []
        computeGrid { result.append(($0, $1)) }
        return result
    }()

    private static func grid(_ body: (AudioEffectInputs, AudioEffectPlan) -> Void) {
        for (input, plan) in all { body(input, plan) }
    }

    private static func computeGrid(_ body: (AudioEffectInputs, AudioEffectPlan) -> Void) {
        for mode in AudioEffectMode.allCases {
            for device in devices {
                for channels in [2, 5, 6, 8] {
                    for kind in [AudioContentKind.film, .music, .documentary, .unknown] {
                        for live in [false, true] {
                            for loudness in AudioLoudnessChoice.allCases {
                                for provider in providers {
                                    for automatic in [true, false] {
                                        var i = T.inputs(T.content(channels, kind, live: live), device, mode: mode, provider: provider)
                                        i.settings.loudness = loudness
                                        i.userChannelsAutomatic = automatic
                                        i.settings.nightStrength = .strong; i.settings.voiceStrength = .light
                                        i.settings.custom.night = .medium; i.settings.custom.voice = .strong; i.settings.custom.taste = .bright
                                        i.settings.custom.loudness = loudness
                                        i.measured = .init(spread: live ? 12 : nil)
                                        body(i, AudioEffectPolicy.plan(i))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func summary(_ i: AudioEffectInputs) -> String {
        "\(i.settings.mode) \(i.device?.name ?? "nil") \(i.content.channelCount)ch \(i.content.kind) live=\(i.content.isLive) loudness=\(i.settings.loudness) auto=\(i.userChannelsAutomatic)"
    }

    @Test func limiterAndLabelsAreConsistent() {
        Self.grid { i, plan in
            let name = Self.summary(i)
            #expect((plan.instances[.lim] != nil) == plan.hasProcessing, "limiter only with processing: \(name)")
            if let limiter = plan.instances[.lim] {
                #expect(limiter.contains(":level=0:") && limiter.hasSuffix(":latency=1"), Comment(rawValue: name))
                let bluetooth = i.device?.isBluetooth == true
                #expect(plan.limiterCeiling == (bluetooth ? 0.794 : 0.891), "Bluetooth lowers the ceiling: \(name)")
            } else { #expect(plan.limiterCeiling == nil, Comment(rawValue: name)) }
            #expect(plan.delayTerms.isEmpty, "the default recipes add no delay: \(name)")
            #expect(!plan.statusLine.isEmpty, Comment(rawValue: name))
            #expect(!(plan.instances[.sur] != nil && plan.instances[.dmx] != nil), "surround and downmix never together: \(name)")
        }
    }

    @Test func originalDoesNothingAtAll() {
        Self.grid { i, plan in
            guard i.settings.mode == .original else { return }
            #expect(plan.instances.isEmpty && !plan.meter && plan.channels == nil && plan.loudness == .off, Comment(rawValue: Self.summary(i)))
        }
    }

    @Test func surroundOnlyOnHeadphonesWithMultichannelSourceAndAProvider() {
        Self.grid { i, plan in
            let name = Self.summary(i)
            #expect((plan.instances[.sur] != nil) == (plan.surround == .active && i.settings.mode != .original), Comment(rawValue: name))
            guard plan.instances[.sur] != nil else { return }
            #expect(i.device?.deviceClass.isHeadphone == true, "speakers and external devices never get headphone surround: \(name)")
            #expect(i.content.channelCount == 6 || i.content.channelCount == 8, "stereo content never gets surround: \(name)")
            #expect(i.userChannelsAutomatic && !i.passthrough && !i.systemSpatialActive, Comment(rawValue: name))
            #expect(i.surroundProvider.serves(channels: i.content.channelCount), Comment(rawValue: name))
        }
    }

    @Test func aDownmixExistsOnlyForSixAndEightChannelsOnAStereoOutput() {
        Self.grid { i, plan in
            guard plan.instances[.dmx] != nil else { return }
            let name = Self.summary(i)
            #expect(i.content.channelCount == 6 || i.content.channelCount == 8, Comment(rawValue: name))
            #expect(!(i.device ?? .unknown).acceptsMultichannel && i.userChannelsAutomatic, "multichannel outputs keep their channels: \(name)")
        }
    }

    @Test func multichannelOutputsKeepTheirChannelsAndDropTheStereoOnlyEffects() {
        Self.grid { i, plan in
            guard i.settings.mode != .original, i.content.channelCount > 2, (i.device ?? .unknown).acceptsMultichannel, i.userChannelsAutomatic else { return }
            let name = Self.summary(i)
            #expect(plan.instances[.sur] == nil && plan.instances[.dmx] == nil, Comment(rawValue: name))
            #expect(plan.instances[.night] == nil && plan.instances[.voice] == nil, "night and voice need stereo: \(name)")
            #expect(plan.channels == .autoSafe, Comment(rawValue: name))
        }
    }

    @Test func nightAndVoiceNeverSeeMoreThanTwoChannels() {
        Self.grid { i, plan in
            guard plan.instances[.night] != nil || plan.instances[.voice] != nil else { return }
            let n = i.content.channelCount
            #expect(n <= 2 || plan.instances[.sur] != nil || plan.instances[.dmx] != nil, "compression after more than two channels adds peaks after the limiter: \(Self.summary(i))")
        }
    }

    @Test func musicIsLeftAloneUnlessTheUserAsked() {
        Self.grid { i, plan in
            guard i.content.kind == .music else { return }
            let name = Self.summary(i)
            switch i.settings.mode {
            case .smart:
                #expect(plan.instances[.voice] == nil && plan.instances[.night] == nil, Comment(rawValue: name))
                if i.settings.loudness == .automatic { #expect(plan.loudness == .off, "no levelling of music by itself: \(name)") }
            case .night, .voice: #expect(plan.instances[.night] == nil && plan.instances[.voice] == nil, "night and voice are not applied to music: \(name)")
            case .custom, .original: break
            }
        }
    }

    @Test func liveNeverUsesTheOnePassAnalysis() {
        Self.grid { i, plan in
            guard i.content.isLive, let graph = plan.instances[.norm] else { return }
            #expect(graph.hasPrefix("dynaudnorm") && plan.loudness != .precise, "a live stream follows the level: \(Self.summary(i))")
        }
    }

    @Test func aFileIsNeverJudgedJumpy() {
        Self.grid { i, plan in if !i.content.isLive { #expect(!plan.jumpIsLarge, Comment(rawValue: Self.summary(i))) } }
    }

    @Test func theSmartModeUsesNeitherTheTasteEqualiserNorNightCompression() {
        Self.grid { i, plan in
            guard i.settings.mode == .smart else { return }
            #expect(plan.instances[.eq] == nil && plan.instances[.night] == nil, Comment(rawValue: Self.summary(i)))
        }
    }

    @Test func theCurveBelongsToTheDevice() {
        Self.grid { i, plan in
            guard plan.instances[.dev] != nil else { return }
            let cls = (i.device ?? .unknown).deviceClass
            #expect([.builtInSpeakers, .wiredHeadphones, .bluetoothHeadphones, .airPods].contains(cls), "external and unknown devices get no curve: \(Self.summary(i))")
        }
    }

    // MARK: Bluetooth is a cap, never a different plan

    @Test func bluetoothChangesNothingButTheConservativeParameters() {
        for mode in AudioEffectMode.allCases {
            for channels in [2, 6] {
                for kind in [AudioContentKind.film, .music] {
                    var wired = T.inputs(T.content(channels, kind), T.wired, mode: mode)
                    var bt = wired
                    bt.device = T.bluetooth
                    wired.settings.custom.taste = .cinema; bt.settings.custom.taste = .cinema
                    let a = AudioEffectPolicy.plan(wired), b = AudioEffectPolicy.plan(bt)
                    #expect(a.chain.ordered.map(\.label) == b.chain.ordered.map(\.label), "the same instances, \(mode) \(channels) \(kind)")
                    if let ceilingA = a.limiterCeiling, let ceilingB = b.limiterCeiling { #expect(ceilingB < ceilingA) }
                }
            }
        }
    }

    /// The caution about the lossy link is keyed on the transport: a Bluetooth device the classifier could not name (a headset with no
    /// headphone word, a Bluetooth speaker) gets the same conservative set as a recognised one.
    @Test func aBluetoothDeviceTheClassifierCouldNotNameStillGetsTheConservativeSet() throws {
        let headset = AudioDeviceFacts(deviceClass: .unknown, transport: .bluetooth, name: "USB 耳机", uid: "x1")
        let speaker = AudioDeviceFacts(deviceClass: .externalSpeakers, transport: .bluetoothLE, name: "HDMI 外接设备", uid: "x2")
        let wiredUnknown = AudioDeviceFacts(deviceClass: .unknown, transport: .usb, name: "USB 耳机", uid: "x3")
        for device in [headset, speaker] {
            let plan = AudioEffectPolicy.plan(T.inputs(T.content(2, .music), device, mode: .custom) { $0.settings.custom.taste = .cinema; $0.settings.custom.loudness = .precise })
            #expect(plan.limiterCeiling == 0.794, "\(device.transport)")
            #expect(plan.reasons.contains(.bluetoothConservative), "\(device.transport)")
            #expect(plan.instances[.eq] == AudioEffectRecipes.taste(.cinema, bluetooth: true))
            #expect(plan.instances[.norm] == AudioEffectRecipes.loudness(.precise, bluetooth: true, sampleRate: 48000))
        }
        let plain = AudioEffectPolicy.plan(T.inputs(T.content(2, .music), wiredUnknown, mode: .custom) { $0.settings.custom.taste = .cinema })
        #expect(plain.limiterCeiling == 0.891 && !plain.reasons.contains(.bluetoothConservative))
    }

    @Test func theConservativeVariantsAreNeverLouder() throws {
        let wired = AudioEffectPolicy.plan(T.inputs(T.content(2), T.wired, mode: .custom) { $0.settings.custom.taste = .cinema })
        let bt = AudioEffectPolicy.plan(T.inputs(T.content(2), T.airPods, mode: .custom) { $0.settings.custom.taste = .cinema })
        let a = try #require(AudioEffectRecipes.parseEqualizer(wired.instances[.eq] ?? "")), b = try #require(AudioEffectRecipes.parseEqualizer(bt.instances[.eq] ?? ""))
        #expect(b.preamp < a.preamp)
        let curveA = try #require(AudioEffectRecipes.parseEqualizer(wired.instances[.dev] ?? "")), curveB = try #require(AudioEffectRecipes.parseEqualizer(bt.instances[.dev] ?? ""))
        #expect(curveB.preamp < curveA.preamp)
    }

    @Test func theLoudnessTargetCeilingFollowsBluetooth() {
        let wired = AudioEffectPolicy.plan(T.inputs(T.content(2), T.wired) { $0.settings.loudness = .precise })
        let bt = AudioEffectPolicy.plan(T.inputs(T.content(2), T.airPods) { $0.settings.loudness = .precise })
        #expect(wired.instances[.norm]?.contains("TP=-2,") == true && bt.instances[.norm]?.contains("TP=-2.5,") == true)
    }

    @Test func aPlanIsDeterministic() {
        let i = T.inputs(T.content(6), T.airPods)
        #expect(AudioEffectPolicy.plan(i) == AudioEffectPolicy.plan(i))
    }

    @Test func everyStatusLineIsBuiltFromThePartsAndReasons() {
        Self.grid { i, plan in
            guard plan.unavailable == nil else { return }
            let active = plan.parts.map(\.text).joined(separator: " + ")
            #expect(plan.activeText == active, Comment(rawValue: Self.summary(i)))
            #expect(plan.statusLine.hasPrefix(active), Comment(rawValue: Self.summary(i)))
            if plan.reasons.isEmpty { #expect(plan.statusLine == active) } else { #expect(plan.statusLine.hasSuffix("）") && plan.statusLine.contains("（")) }
        }
    }
}
