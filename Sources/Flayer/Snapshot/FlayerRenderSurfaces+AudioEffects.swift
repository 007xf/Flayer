import AppKit
import SwiftUI

/// A stand-in for the audio-effect controller in pictures and tests: it plans with the real pure policy from fixed inputs
/// (a fake device with a neutral name, never one of this machine's real outputs) and answers the same intents with the same rules
/// (a manual edit of an effect row switches to 自定义, seeded with the plan; a strength, the device class and the device delay do not).
@MainActor
final class AudioEffectFixtureSource: AudioEffectInspecting {
    struct Device {
        var name: String
        var automaticClass: AudioDeviceClass
        var classOverride: AudioDeviceClass?
        var transport: AudioDeviceTransport
        var recognised = true
        var offset = 0.0

        var effectiveClass: AudioDeviceClass { classOverride ?? automaticClass }
        var facts: AudioDeviceFacts { AudioDeviceFacts(deviceClass: effectiveClass, transport: transport, name: name, uid: "fixture-" + name) }
    }

    let changes = AudioEffectStateChanges()
    var settings = AudioEffectSettings()
    var device: Device
    var content: AudioContentFacts
    var engine: FlayerEngineKind = .mpv
    var passthrough = false
    var hasMedia = true
    var paused = false
    var systemSpatial = false
    var provider: AudioSurroundProvider = .sofalizer(sofaPath: "/fixture/hrtf.sofa")
    var measured: AudioMeasuredLoudness?
    var jumpWasLarge = false
    var startsWithDeviceAdjustment = false
    /// Every change the intents made, in order, for tests.
    private(set) var log: [String] = []

    init(device: Device, content: AudioContentFacts) { self.device = device; self.content = content }

    // MARK: Fake devices (neutral names)

    // Computed, so that the names follow the sample-text mode (`--sample-text latin`) of the run.
    static var speakers: Device { Device(name: FlayerRenderSampleText.pick("MacBook Pro 扬声器", latin: "Built-in Speakers"), automaticClass: .builtInSpeakers, transport: .builtIn) }  // l10n-ignore
    static let airPods = Device(name: "AirPods Pro", automaticClass: .airPods, transport: .bluetooth)
    static var usbHeadset: Device { Device(name: FlayerRenderSampleText.pick("USB 耳机", latin: "USB Headset"), automaticClass: .unknown, transport: .usb, recognised: false) }  // l10n-ignore
    static var hdmi: Device { Device(name: FlayerRenderSampleText.pick("HDMI 外接设备", latin: "HDMI External Device"), automaticClass: .externalSpeakers, transport: .hdmi) }  // l10n-ignore

    static let film51 = AudioContentFacts(channelCount: 6, layoutName: "5.1", kind: .film, kindSource: .tmdb)

    // MARK: State

    private var inputs: AudioEffectInputs {
        var i = AudioEffectInputs(content: content, settings: settings, device: device.facts)
        i.engine = engine; i.passthrough = passthrough; i.systemSpatialActive = systemSpatial; i.surroundProvider = provider
        i.measured = measured; i.jumpWasLarge = jumpWasLarge; i.deviceDelayOffset = device.offset
        return i
    }

    var plan: AudioEffectPlan { AudioEffectPolicy.plan(inputs) }

    var inspectorState: AudioEffectInspectorState {
        let plan = self.plan
        var state = AudioEffectInspectorState()
        state.settings = settings
        state.availability = !hasMedia ? .noMedia : plan.unavailable == .passthrough ? .passthrough : plan.unavailable == .avfoundation ? .avfoundation : .normal
        state.statusLine = hasMedia ? plan.statusLine : AudioEffectPolicy.waitingText
        state.surround = hasMedia ? plan.surround : nil
        state.isLive = hasMedia && content.isLive
        state.device = deviceRow
        let visible = hasMedia && engine == .mpv && !passthrough && plan.meter && plan.unavailable == nil
        let target = plan.targetLUFS ?? AudioEffectRecipes.nominalTargetLUFS
        let value = measured?.shortTerm
        state.loudness = AudioEffectController.LoudnessReadout(isVisible: visible, isPaused: hasMedia && paused, shortTerm: value, spread: measured?.spread,
                                                               target: plan.targetLUFS, levelWord: value.map { AudioEffectPolicy.levelWord(measured: $0, target: target) },
                                                               showsJumpChip: AudioEffectPolicy.showsJumpChip(measured))
        state.hudEffectPieces = AudioEffectPolicy.hudEffectPieces(mode: settings.mode, plan: plan, device: device.facts)
        state.hudEffect = state.hudEffectPieces.joined(separator: " · ")
        state.hudLoudnessPieces = visible || passthrough
            ? AudioEffectPolicy.hudLoudnessPieces(measured: measured, target: state.loudness.target, paused: paused, passthrough: passthrough) : ["—"]
        state.hudLoudness = state.hudLoudnessPieces.joined(separator: " · ")
        state.hudDeviceDelay = AudioEffectPolicy.hudDeviceDelay(device.offset)
        state.hudDeviceDelaySeconds = device.offset
        return state
    }

    private var deviceRow: AudioEffectController.DeviceRow {
        let facts = device.facts
        var parts = [facts.transportTitle]
        if device.classOverride == nil { parts.append(device.recognised ? AudioEffectController.recognisedCaption(device.automaticClass.title) : FL("没认出类型")) }
        if abs(device.offset) >= 0.005 { parts.append(FL("设备延迟 \(FL("\(FlayerL10n.decimal("%+.2f", device.offset)) 秒"))")) }
        if engine == .avfoundation, facts.deviceClass == .airPods, settings.allowSystemSpatial { parts.append(FL("空间音频由系统决定")) }
        return AudioEffectController.DeviceRow(uid: facts.uid, name: device.name, deviceClass: facts.deviceClass, automaticClass: device.automaticClass,
                                               recognised: device.recognised, classOverridden: device.classOverride != nil, transportTitle: facts.transportTitle,
                                               delayOffset: device.offset, surroundOverride: nil, symbol: AudioDeviceSwitchNotice.symbolName(for: facts),
                                               caption: parts.joined(separator: AudioEffectController.captionSeparator), captionParts: parts)
    }

    // MARK: Intents

    func setMode(_ mode: AudioEffectMode) { settings.mode = mode; log.append("mode"); changes.count += 1 }

    func editEffect(_ change: (inout AudioCustomEffects) -> Void) {
        if settings.mode != .custom {
            let plan = self.plan
            if plan.unavailable == nil { settings.custom = plan.customSeed }
            settings.mode = .custom
        }
        change(&settings.custom)
        log.append("effect"); changes.count += 1
    }

    func setNightStrength(_ strength: AudioEffectStrength) { settings.nightStrength = strength; log.append("night"); changes.count += 1 }
    func setVoiceStrength(_ strength: AudioEffectStrength) { settings.voiceStrength = strength; log.append("voice"); changes.count += 1 }
    func setDeviceClass(_ deviceClass: AudioDeviceClass?) { device.classOverride = deviceClass; log.append("class"); changes.count += 1 }
    func setDeviceDelay(_ seconds: Double) { device.offset = seconds; log.append("delay"); changes.count += 1 }
}

extension FlayerRenderSurfaces {
    // MARK: Scenarios

    private static func fixture(_ device: AudioEffectFixtureSource.Device, _ content: AudioContentFacts, mode: AudioEffectMode = .smart,
                                configure: (AudioEffectFixtureSource) -> Void = { _ in }) -> AudioEffectFixtureSource {
        let source = AudioEffectFixtureSource(device: device, content: content)
        source.settings.mode = mode
        // A calm, plausible reading: the level near the target.
        source.measured = AudioMeasuredLoudness(shortTerm: -18, spread: 3)
        configure(source)
        return source
    }

    private static func customised(_ source: AudioEffectFixtureSource) {
        source.settings.custom.taste = .cinema
        source.settings.custom.night = .off
        source.settings.custom.voice = .light
        source.settings.custom.loudness = .light
    }

    private static func audioInspector(_ name: String, state: FlayerRenderFixture.State = .playing, tall: Bool = false, equalizer: Bool = false,
                                       source: @escaping @MainActor () -> AudioEffectFixtureSource) -> FlayerRenderSurface {
        .init(name: name, group: "inspector", size: CGSize(width: 1180, height: tall ? 1500 : 720), usesWindowSize: !tall, overVideo: true) { env in
            mainStage(env, state, recents: true) { session in
                session.ui.inspectorVisible = true
                session.ui.inspectorTab = .audio
                session.ui.audio.equalizerEnabled = equalizer
                AudioEffectInspectorSources.stand = source()
            }
        }
    }

    static let audioEffects: [FlayerRenderSurface] = [
        audioInspector("inspector-audio") { fixture(AudioEffectFixtureSource.airPods, AudioEffectFixtureSource.film51) },
        // Same device and target, with the measured value respectively below and above both target ticks.
        audioInspector("inspector-audio-loudness-low", tall: true) {
            fixture(AudioEffectFixtureSource.airPods, AudioEffectFixtureSource.film51) { $0.measured = AudioMeasuredLoudness(shortTerm: -32, spread: 3) }
        },
        audioInspector("inspector-audio-loudness-high", tall: true) {
            fixture(AudioEffectFixtureSource.airPods, AudioEffectFixtureSource.film51) { $0.measured = AudioMeasuredLoudness(shortTerm: -9, spread: 3) }
        },
        audioInspector("inspector-audio-effects-smart-speakers") { fixture(AudioEffectFixtureSource.speakers, .stereo) },
        audioInspector("inspector-audio-effects-smart-speakers-live") {
            fixture(AudioEffectFixtureSource.speakers, AudioContentFacts(channelCount: 2, layoutName: "stereo", isLive: true, isOnlineVideo: true)) {
                $0.measured = AudioMeasuredLoudness(shortTerm: -11, spread: 12); $0.jumpWasLarge = true
            }
        },
        audioInspector("inspector-audio-effects-original") { fixture(AudioEffectFixtureSource.airPods, AudioEffectFixtureSource.film51, mode: .original) },
        audioInspector("inspector-audio-effects-night") { fixture(AudioEffectFixtureSource.airPods, AudioEffectFixtureSource.film51, mode: .night) },
        audioInspector("inspector-audio-effects-voice") { fixture(AudioEffectFixtureSource.speakers, .stereo, mode: .voice) { $0.settings.voiceStrength = .light } },
        audioInspector("inspector-audio-effects-custom", tall: true, equalizer: true) {
            fixture(AudioEffectFixtureSource.airPods, AudioEffectFixtureSource.film51, mode: .custom, configure: customised)
        },
        audioInspector("inspector-audio-effects-device-adjust") {
            fixture({ var d = AudioEffectFixtureSource.airPods; d.offset = 0.12; return d }(), AudioEffectFixtureSource.film51) { $0.startsWithDeviceAdjustment = true }
        },
        audioInspector("inspector-audio-effects-unknown-device") {
            fixture(AudioEffectFixtureSource.usbHeadset, .stereo) { $0.startsWithDeviceAdjustment = true }
        },
        audioInspector("inspector-audio-effects-avfoundation") {
            fixture(AudioEffectFixtureSource.airPods, AudioEffectFixtureSource.film51, mode: .night) { $0.engine = .avfoundation; $0.settings.allowSystemSpatial = true }
        },
        audioInspector("inspector-audio-effects-passthrough") { fixture(AudioEffectFixtureSource.hdmi, AudioEffectFixtureSource.film51) { $0.passthrough = true } },
        audioInspector("inspector-audio-effects-surround-unavailable-stereo", tall: true) {
            fixture(AudioEffectFixtureSource.airPods, .stereo, mode: .custom, configure: customised)
        },
        audioInspector("inspector-audio-effects-surround-unavailable-speakers", tall: true) {
            fixture(AudioEffectFixtureSource.speakers, AudioEffectFixtureSource.film51, mode: .custom, configure: customised)
        },
        audioInspector("inspector-audio-effects-surround-unavailable-no-data", tall: true) {
            fixture(AudioEffectFixtureSource.airPods, AudioEffectFixtureSource.film51, mode: .custom) { customised($0); $0.provider = .unavailable }
        },
        audioInspector("inspector-audio-effects-surround-unavailable-system-spatial", tall: true) {
            fixture(AudioEffectFixtureSource.airPods, AudioEffectFixtureSource.film51, mode: .custom) { customised($0); $0.systemSpatial = true }
        },
        audioInspector("inspector-audio-effects-live", state: .live, tall: true) {
            fixture(AudioEffectFixtureSource.speakers, AudioContentFacts(channelCount: 2, layoutName: "stereo", isLive: true, isOnlineVideo: true), mode: .custom) {
                customised($0); $0.settings.custom.loudness = .precise
            }
        },
        audioInspector("inspector-audio-effects-idle") { fixture(AudioEffectFixtureSource.airPods, .stereo) { $0.hasMedia = false; $0.measured = nil } },
        audioInspector("inspector-audio-effects-paused") { fixture(AudioEffectFixtureSource.airPods, AudioEffectFixtureSource.film51) { $0.paused = true } },

        // The playback-information card with the audio rows, and the device-switch notices.
        .init(name: "hud-playback-info", group: "osd", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) {
                $0.ui.options.playbackInfoOverlay = true
                AudioEffectInspectorSources.stand = fixture({ var d = AudioEffectFixtureSource.airPods; d.offset = 0.12; return d }(), AudioEffectFixtureSource.film51)
            }
        },
        .init(name: "hud-playback-info-passthrough", group: "osd", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) {
                $0.ui.options.playbackInfoOverlay = true
                AudioEffectInspectorSources.stand = fixture(AudioEffectFixtureSource.hdmi, AudioEffectFixtureSource.film51) { $0.passthrough = true }
            }
        },
        .init(name: "hud-playback-info-avfoundation", group: "osd", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) {
                $0.ui.options.playbackInfoOverlay = true
                AudioEffectInspectorSources.stand = fixture(AudioEffectFixtureSource.airPods, AudioEffectFixtureSource.film51) { $0.engine = .avfoundation }
            }
        },
        .init(name: "osd-audio-device-switch", group: "osd", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) { session in
                let inputs = AudioDeviceSwitchNotice.Inputs(previous: AudioEffectFixtureSource.speakers.facts, current: AudioEffectFixtureSource.airPods.facts, planChanged: true)
                session.ui.osd = FlayerOSDItem(symbol: AudioDeviceSwitchNotice.symbolName(for: inputs.current), text: AudioDeviceSwitchNotice.noticeText(inputs))
            }
        },
        .init(name: "osd-audio-device-switch-offset", group: "osd", usesWindowSize: true, overVideo: true) { env in
            mainStage(env, .playing) { session in
                let inputs = AudioDeviceSwitchNotice.Inputs(previous: AudioEffectFixtureSource.airPods.facts, current: AudioEffectFixtureSource.hdmi.facts, planChanged: false,
                                                            mode: .original, offset: -0.04)
                session.ui.osd = FlayerOSDItem(symbol: AudioDeviceSwitchNotice.symbolName(for: inputs.current), text: AudioDeviceSwitchNotice.noticeText(inputs))
            }
        },
    ]
}
