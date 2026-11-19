import Foundation
import Testing
@testable import Flayer

/// The pure policy: the four situations of audio-ui-design 1.8, a table of further cases, the rules that must
/// hold for every combination of inputs, and the words (status line, HUD, readout).
@Suite("Audio effect policy")
struct AudioEffectPolicyTests {
    // MARK: Builders

    static let speakers = AudioDeviceFacts(deviceClass: .builtInSpeakers, transport: .builtIn, name: "Mac 内置扬声器", uid: "spk")
    static let wired = AudioDeviceFacts(deviceClass: .wiredHeadphones, transport: .builtIn, name: "有线耳机", uid: "wired")
    static let airPods = AudioDeviceFacts(deviceClass: .airPods, transport: .bluetooth, name: "AirPods Pro", uid: "ap")
    static let bluetooth = AudioDeviceFacts(deviceClass: .bluetoothHeadphones, transport: .bluetooth, name: "WH-1000XM5", uid: "bt")
    static let hdmi = AudioDeviceFacts(deviceClass: .externalSpeakers, transport: .hdmi, name: "Denon AVR", uid: "hdmi")
    static let hdmiStereo = AudioDeviceFacts(deviceClass: .externalSpeakers, transport: .hdmi, name: "LG TV", uid: "tv", outputChannels: 2)
    static let usb = AudioDeviceFacts(deviceClass: .externalSpeakers, transport: .usb, name: "桌面音箱", uid: "usb")
    static let usbMulti = AudioDeviceFacts(deviceClass: .externalSpeakers, transport: .usb, name: "桌面音箱", uid: "usb", outputChannels: 8)
    static let airPlay = AudioDeviceFacts(deviceClass: .airPlay, transport: .airPlay, name: "客厅 HomePod", uid: "ap2")
    static let unknown = AudioDeviceFacts(deviceClass: .unknown, transport: .other, name: "Mystery DAC", uid: "x")

    static let sofa = AudioSurroundProvider.sofalizer(sofaPath: "/data/a.sofa")

    static func content(_ channels: Int, _ kind: AudioContentKind = .film, live: Bool = false, rate: Int = 48000) -> AudioContentFacts {
        AudioContentFacts(channelCount: channels, layoutName: nil, kind: kind, isLive: live, sampleRate: rate)
    }

    static func inputs(_ content: AudioContentFacts, _ device: AudioDeviceFacts?, mode: AudioEffectMode = .smart, provider: AudioSurroundProvider = sofa,
                       _ edit: (inout AudioEffectInputs) -> Void = { _ in }) -> AudioEffectInputs {
        var i = AudioEffectInputs(content: content, device: device)
        i.settings.mode = mode
        i.surroundProvider = provider
        edit(&i)
        return i
    }

    static func labels(_ plan: AudioEffectPlan) -> String { plan.chain.ordered.map(\.label.rawValue).joined(separator: ",") }

    // MARK: The four situations of the design (smart mode)

    @Test func airPodsAndAFiveOneFilmGetSurroundAndLightBalance() {
        let plan = AudioEffectPolicy.plan(Self.inputs(Self.content(6), Self.airPods))
        #expect(plan.statusLine == "耳机环绕 + 轻度音量平衡（AirPods Pro、5.1 声道电影、蓝牙用保守设置）")
        #expect(Self.labels(plan) == "sur,mi,norm,lim")
        #expect(plan.surround == .active && plan.loudness == .light && plan.limiterCeiling == 0.794 && plan.channels == .stereo)
    }

    @Test func builtInSpeakersAndAJumpyStereoLiveStreamGetTheSpeakerCurveAndFastBalance() {
        let plan = AudioEffectPolicy.plan(Self.inputs(Self.content(2, .unknown, live: true), Self.speakers) { $0.measured = .init(shortTerm: -30, spread: 12) })
        #expect(plan.statusLine == "扬声器曲线 + 快速音量平衡（Mac 内置扬声器、直播音量起伏大）")
        #expect(Self.labels(plan) == "mi,norm,dev,lim")
        #expect(plan.loudness == .strong && plan.jumpIsLarge && plan.instances[.norm]?.hasPrefix("dynaudnorm") == true)
    }

    @Test func wiredHeadphonesAndMusicGetOnlyTheCurve() {
        let plan = AudioEffectPolicy.plan(Self.inputs(Self.content(2, .music), Self.wired))
        // The design's mock-up writes a comma before the last reason; the format rule (reasons joined by 、) is followed.
        #expect(plan.statusLine == "耳机曲线（有线耳机、识别为音乐、不调音量和人声）")
        #expect(Self.labels(plan) == "mi,dev,lim")
        #expect(plan.loudness == .off && plan.voice == nil && plan.night == nil)
    }

    @Test func anHDMIReceiverAndAFiveOneFilmGetTheChannelsUntouched() {
        let plan = AudioEffectPolicy.plan(Self.inputs(Self.content(6), Self.hdmi))
        #expect(plan.statusLine == "保持 5.1 声道原样输出（HDMI 外接设备、多声道直接交给设备）")
        #expect(Self.labels(plan) == "mi", "only the meter: nothing changes the sound")
        #expect(plan.channels == .autoSafe && plan.limiterCeiling == nil && plan.downmix == .none && !plan.hasProcessing)
    }

    // MARK: Further lines of the design

    @Test func theOtherLinesOfTheMockUp() {
        // 原声 with a device offset.
        let original = AudioEffectPolicy.plan(Self.inputs(Self.content(6), Self.airPods, mode: .original) { $0.deviceDelayOffset = 0.2 })
        #expect(original.statusLine == "不做处理（只保留这台设备的延迟设置）")
        // 夜间.
        let night = AudioEffectPolicy.plan(Self.inputs(Self.content(6), Self.airPods, mode: .night))
        #expect(night.statusLine == "夜间压缩（中） + 耳机环绕（AirPods Pro、5.1 声道电影、蓝牙用保守设置）")
        // 人声.
        let voice = AudioEffectPolicy.plan(Self.inputs(Self.content(2), Self.speakers, mode: .voice) { $0.settings.voiceStrength = .light })
        #expect(voice.statusLine == "人声增强（轻） + 扬声器曲线（Mac 内置扬声器）")
        // 自定义.
        let custom = AudioEffectPolicy.plan(Self.inputs(Self.content(2), Self.airPods, mode: .custom))
        #expect(custom.statusLine == "按下面的设置（AirPods Pro、蓝牙用保守设置）")
        // An unrecognised device.
        let unknown = AudioEffectPolicy.plan(Self.inputs(Self.content(2, .unknown), Self.unknown))
        #expect(unknown.statusLine == "轻度音量平衡（没认出这台设备，按通用设备处理）")
        // AirPods and a five-one film, but no surround data.
        let missing = AudioEffectPolicy.plan(Self.inputs(Self.content(6), Self.airPods, provider: .unavailable))
        #expect(missing.statusLine == "对白优先的立体声 + 轻度音量平衡（AirPods Pro、5.1 声道电影、蓝牙用保守设置、耳机环绕不可用）")
        // The live fallback of 精确.
        let live = AudioEffectPolicy.plan(Self.inputs(Self.content(2, .unknown, live: true), Self.airPods, mode: .custom) { $0.settings.custom.loudness = .precise })
        #expect(live.statusLine == "按下面的设置（AirPods Pro、音量标准化改用「强」、直播不能提前分析、蓝牙用保守设置）")
        #expect(AudioEffectPolicy.waitingText == "等待片源信息")
    }

    @Test func theTwoStatesWithoutAChain() {
        var passthrough = Self.inputs(Self.content(6), Self.hdmi); passthrough.passthrough = true
        let a = AudioEffectPolicy.plan(passthrough)
        #expect(a.statusLine == "音频直通已打开，声音原样交给外部解码器，音效不可用。" && a.unavailable == .passthrough && a.instances.isEmpty && !a.meter && a.channels == nil)
        var system = Self.inputs(Self.content(6), Self.airPods); system.engine = .avfoundation
        let b = AudioEffectPolicy.plan(system)
        #expect(b.statusLine == "系统 AVFoundation 内核只能用均衡器。HDR 片源默认用这个内核播放。" && b.unavailable == .avfoundation && b.instances.isEmpty)
        // The engine wins over passthrough: AVFoundation has no af chain at all.
        system.passthrough = true
        #expect(AudioEffectPolicy.plan(system).unavailable == .avfoundation)
    }

    // MARK: Table: further policy cases

    struct Row: Sendable, CustomTestStringConvertible {
        let name: String
        let inputs: AudioEffectInputs
        let labels: String
        let status: String
        var testDescription: String { name }
    }

    static let rows: [Row] = [
        Row(name: "speakers, stereo film", inputs: inputs(content(2), speakers), labels: "mi,norm,dev,lim", status: "扬声器曲线 + 轻度音量平衡（Mac 内置扬声器）"),
        Row(name: "speakers, 5.1 film", inputs: inputs(content(6), speakers), labels: "dmx,mi,norm,dev,lim",
            status: "对白优先的立体声 + 扬声器曲线 + 轻度音量平衡（Mac 内置扬声器、5.1 声道电影）"),
        Row(name: "speakers, 7.1 series", inputs: inputs(content(8, .series), speakers), labels: "dmx,mi,norm,dev,lim",
            status: "对白优先的立体声 + 扬声器曲线 + 轻度音量平衡（Mac 内置扬声器、7.1 声道）"),
        Row(name: "wired, stereo film", inputs: inputs(content(2), wired), labels: "mi,norm,dev,lim", status: "耳机曲线 + 轻度音量平衡（有线耳机）"),
        Row(name: "wired, 5.1 film, sofalizer", inputs: inputs(content(6), wired), labels: "sur,mi,norm,lim", status: "耳机环绕 + 轻度音量平衡（有线耳机、5.1 声道电影）"),
        Row(name: "wired, 5.1 film, no surround data", inputs: inputs(content(6), wired, provider: .unavailable), labels: "dmx,mi,norm,lim",
            status: "对白优先的立体声 + 轻度音量平衡（有线耳机、5.1 声道电影、耳机环绕不可用）"),
        Row(name: "wired, 7.1 film, headphone fallback", inputs: inputs(content(8), wired, provider: .headphoneFallback(hrirByChannels: [6: "/a.wav", 8: "/b.wav"])),
            labels: "sur,mi,norm,lim", status: "耳机环绕 + 轻度音量平衡（有线耳机、7.1 声道电影）"),
        Row(name: "wired, 7.1 film, fallback has no 7.1 file", inputs: inputs(content(8), wired, provider: .headphoneFallback(hrirByChannels: [6: "/a.wav"])),
            labels: "dmx,mi,norm,lim", status: "对白优先的立体声 + 轻度音量平衡（有线耳机、7.1 声道电影、耳机环绕不可用）"),
        Row(name: "bluetooth, stereo music", inputs: inputs(content(2, .music), bluetooth), labels: "mi,dev,lim",
            status: "耳机曲线（WH-1000XM5、识别为音乐、不调音量和人声、蓝牙用保守设置）"),
        Row(name: "airpods, stereo film", inputs: inputs(content(2), airPods), labels: "mi,norm,dev,lim", status: "耳机曲线 + 轻度音量平衡（AirPods Pro、蓝牙用保守设置）"),
        Row(name: "airpods, 7.1 series", inputs: inputs(content(8, .series), airPods), labels: "sur,mi,norm,lim", status: "耳机环绕 + 轻度音量平衡（AirPods Pro、7.1 声道、蓝牙用保守设置）"),
        Row(name: "hdmi, 7.1", inputs: inputs(content(8), hdmi), labels: "mi", status: "保持 7.1 声道原样输出（HDMI 外接设备、多声道直接交给设备）"),
        Row(name: "hdmi, stereo film", inputs: inputs(content(2), hdmi), labels: "mi,norm,lim", status: "轻度音量平衡（HDMI 外接设备）"),
        Row(name: "hdmi display that takes two channels, 5.1 film", inputs: inputs(content(6), hdmiStereo), labels: "dmx,mi,norm,lim",
            status: "对白优先的立体声 + 轻度音量平衡（HDMI 外接设备、5.1 声道电影）"),
        Row(name: "usb speakers, stereo film", inputs: inputs(content(2), usb), labels: "mi,norm,lim", status: "轻度音量平衡（桌面音箱）"),
        Row(name: "usb speakers, 5.1 film (stereo assumed)", inputs: inputs(content(6), usb), labels: "dmx,mi,norm,lim",
            status: "对白优先的立体声 + 轻度音量平衡（桌面音箱、5.1 声道电影）"),
        Row(name: "usb speakers that report 8 channels, 5.1", inputs: inputs(content(6), usbMulti), labels: "mi", status: "保持 5.1 声道原样输出（桌面音箱、多声道直接交给设备）"),
        Row(name: "airplay, stereo series", inputs: inputs(content(2, .series), airPlay), labels: "mi,norm,lim", status: "轻度音量平衡（客厅 HomePod）"),
        Row(name: "airplay, 5.1 film", inputs: inputs(content(6), airPlay), labels: "dmx,mi,norm,lim", status: "对白优先的立体声 + 轻度音量平衡（客厅 HomePod、5.1 声道电影）"),
        Row(name: "unknown device, stereo film", inputs: inputs(content(2), unknown), labels: "mi,norm,lim", status: "轻度音量平衡（没认出这台设备，按通用设备处理）"),
        Row(name: "no device yet", inputs: inputs(content(2), nil), labels: "mi,norm,lim", status: "轻度音量平衡（没认出这台设备，按通用设备处理）"),
        Row(name: "live, calm", inputs: inputs(content(2, .unknown, live: true), speakers) { $0.measured = .init(shortTerm: -20, spread: 3) }, labels: "mi,norm,dev,lim",
            status: "扬声器曲线 + 轻度音量平衡（Mac 内置扬声器）"),
        Row(name: "live, not measured yet", inputs: inputs(content(2, .unknown, live: true), speakers), labels: "mi,norm,dev,lim", status: "扬声器曲线 + 轻度音量平衡（Mac 内置扬声器）"),
        Row(name: "live, spread between the thresholds, was calm", inputs: inputs(content(2, .unknown, live: true), speakers) { $0.measured = .init(spread: 7) },
            labels: "mi,norm,dev,lim", status: "扬声器曲线 + 轻度音量平衡（Mac 内置扬声器）"),
        Row(name: "live, spread between the thresholds, was jumpy", inputs: inputs(content(2, .unknown, live: true), speakers) { $0.measured = .init(spread: 7); $0.jumpWasLarge = true },
            labels: "mi,norm,dev,lim", status: "扬声器曲线 + 快速音量平衡（Mac 内置扬声器、直播音量起伏大）"),
        Row(name: "live, calm again after jumpy", inputs: inputs(content(2, .unknown, live: true), speakers) { $0.measured = .init(spread: 5); $0.jumpWasLarge = true },
            labels: "mi,norm,dev,lim", status: "扬声器曲线 + 轻度音量平衡（Mac 内置扬声器）"),
        Row(name: "live music", inputs: inputs(content(2, .music, live: true), speakers) { $0.measured = .init(spread: 14) }, labels: "mi,dev,lim",
            status: "扬声器曲线（Mac 内置扬声器、识别为音乐、不调音量和人声）"),
        Row(name: "documentary on speakers", inputs: inputs(content(2, .documentary), speakers), labels: "mi,norm,dev,voice,lim",
            status: "人声增强（轻） + 扬声器曲线 + 轻度音量平衡（Mac 内置扬声器、识别为纪录片）"),
        Row(name: "animation, 5.1, airpods", inputs: inputs(content(6, .animation), airPods), labels: "sur,mi,norm,voice,lim",
            status: "人声增强（轻） + 耳机环绕 + 轻度音量平衡（AirPods Pro、5.1 声道、识别为动画、蓝牙用保守设置）"),
        Row(name: "night medium, airpods, 5.1 film", inputs: inputs(content(6), airPods, mode: .night), labels: "sur,mi,night,lim",
            status: "夜间压缩（中） + 耳机环绕（AirPods Pro、5.1 声道电影、蓝牙用保守设置）"),
        Row(name: "night strong, speakers, stereo", inputs: inputs(content(2), speakers, mode: .night) { $0.settings.nightStrength = .strong }, labels: "mi,dev,night,lim",
            status: "夜间压缩（强） + 扬声器曲线（Mac 内置扬声器）"),
        Row(name: "night on music", inputs: inputs(content(2, .music), wired, mode: .night), labels: "mi,dev,lim", status: "耳机曲线（有线耳机、音乐通常不需要）"),
        Row(name: "voice strong, speakers, 5.1", inputs: inputs(content(6), speakers, mode: .voice) { $0.settings.voiceStrength = .strong }, labels: "dmx,mi,dev,voice,lim",
            status: "人声增强（强） + 对白优先的立体声 + 扬声器曲线（Mac 内置扬声器、5.1 声道电影）"),
        Row(name: "voice light, speakers, 5.1", inputs: inputs(content(6), speakers, mode: .voice) { $0.settings.voiceStrength = .light }, labels: "dmx,mi,dev,voice,lim",
            status: "人声增强（轻） + 对白优先的立体声 + 扬声器曲线（Mac 内置扬声器、5.1 声道电影）"),
        Row(name: "voice on music", inputs: inputs(content(2, .music), speakers, mode: .voice), labels: "mi,dev,lim", status: "扬声器曲线（Mac 内置扬声器、音乐通常不需要）"),
        Row(name: "night on hdmi 5.1 is left out", inputs: inputs(content(6), hdmi, mode: .night), labels: "mi",
            status: "保持 5.1 声道原样输出（HDMI 外接设备、多声道直接交给设备）"),
        Row(name: "original", inputs: inputs(content(6), wired, mode: .original), labels: "", status: "不做处理"),
        Row(name: "custom, everything on, airpods, 5.1", inputs: inputs(content(6), airPods, mode: .custom) {
            $0.settings.custom.night = .medium; $0.settings.custom.voice = .light; $0.settings.custom.taste = .warm; $0.settings.custom.loudness = .strong
        }, labels: "sur,mi,norm,eq,dev,voice,night,lim", status: "按下面的设置（AirPods Pro、蓝牙用保守设置）"),
        Row(name: "custom live precise falls back to strong", inputs: inputs(content(2, .unknown, live: true), speakers, mode: .custom) { $0.settings.custom.loudness = .precise },
            labels: "mi,norm,dev,lim", status: "按下面的设置（Mac 内置扬声器、音量标准化改用「强」、直播不能提前分析）"),
        Row(name: "custom, surround off, wired 5.1", inputs: inputs(content(6), wired, mode: .custom) { $0.settings.custom.surround = false }, labels: "dmx,mi,dev,lim",
            status: "按下面的设置（有线耳机）"),
        Row(name: "custom, night and taste on hdmi 5.1: night is left out", inputs: inputs(content(6), hdmi, mode: .custom) {
            $0.settings.custom.night = .strong; $0.settings.custom.taste = .bassBoost
        }, labels: "mi,eq,lim", status: "按下面的设置（HDMI 外接设备、多声道直接交给设备）"),
        Row(name: "custom, correction off, speakers", inputs: inputs(content(2), speakers, mode: .custom) { $0.settings.custom.deviceCorrection = false }, labels: "mi",
            status: "按下面的设置（Mac 内置扬声器）"),
        Row(name: "explicit 精确 on speakers, 44.1 kHz", inputs: inputs(content(2, rate: 44100), speakers) { $0.settings.loudness = .precise }, labels: "mi,norm,dev,lim",
            status: "扬声器曲线 + 精确音量平衡（Mac 内置扬声器）"),
        Row(name: "explicit 轻 applies to music", inputs: inputs(content(2, .music), wired) { $0.settings.loudness = .light }, labels: "mi,norm,dev,lim", status: "耳机曲线 + 轻度音量平衡（有线耳机）"),
        Row(name: "explicit 关闭 on speakers", inputs: inputs(content(2), speakers) { $0.settings.loudness = .off }, labels: "mi,dev,lim", status: "扬声器曲线（Mac 内置扬声器）"),
        Row(name: "explicit 强 on hdmi 5.1", inputs: inputs(content(6), hdmi) { $0.settings.loudness = .strong }, labels: "mi,norm,lim",
            status: "保持 5.1 声道原样输出 + 快速音量平衡（HDMI 外接设备、多声道直接交给设备）"),
        Row(name: "explicit 精确 on a live stream in smart", inputs: inputs(content(2, .unknown, live: true), wired) { $0.settings.loudness = .precise }, labels: "mi,norm,dev,lim",
            status: "耳机曲线 + 快速音量平衡（有线耳机、音量标准化改用「强」、直播不能提前分析）"),
        Row(name: "the user's own channel layout rules", inputs: inputs(content(6), wired) { $0.userChannelsAutomatic = false }, labels: "mi", status: "不做处理（有线耳机）"),
        Row(name: "system spatial audio is in charge", inputs: inputs(content(6), wired) { $0.systemSpatialActive = true }, labels: "dmx,mi,norm,lim",
            status: "对白优先的立体声 + 轻度音量平衡（有线耳机、5.1 声道电影）"),
        Row(name: "surround off for this device", inputs: inputs(content(6), wired) { $0.deviceSurroundOverride = false }, labels: "dmx,mi,norm,lim",
            status: "对白优先的立体声 + 轻度音量平衡（有线耳机、5.1 声道电影）"),
        Row(name: "surround on for this device although off globally", inputs: inputs(content(6), wired) { $0.settings.surround = false; $0.deviceSurroundOverride = true },
            labels: "sur,mi,norm,lim", status: "耳机环绕 + 轻度音量平衡（有线耳机、5.1 声道电影）"),
        Row(name: "surround off globally", inputs: inputs(content(6), wired) { $0.settings.surround = false }, labels: "dmx,mi,norm,lim",
            status: "对白优先的立体声 + 轻度音量平衡（有线耳机、5.1 声道电影）"),
        Row(name: "five channels are left to mpv", inputs: inputs(content(5), speakers), labels: "mi,norm,dev,lim", status: "扬声器曲线 + 轻度音量平衡（Mac 内置扬声器）"),
        Row(name: "mono on speakers", inputs: inputs(content(1), speakers), labels: "mi,norm,dev,lim", status: "扬声器曲线 + 轻度音量平衡（Mac 内置扬声器）"),
        Row(name: "night is left out when more than two channels reach it", inputs: inputs(content(5), speakers, mode: .night), labels: "mi,dev,lim", status: "扬声器曲线（Mac 内置扬声器）"),
    ]

    @Test(arguments: AudioEffectPolicyTests.rows)
    func theTableOfCases(row: Row) {
        let plan = AudioEffectPolicy.plan(row.inputs)
        #expect(Self.labels(plan) == row.labels, "instances of \(row.name)")
        #expect(plan.statusLine == row.status, "status of \(row.name)")
    }

    @Test func theTableHasAtLeastThirtyCases() { #expect(Self.rows.count >= 30) }

    // MARK: Details of single plans

    @Test func theVoiceDownmixIsUsedOnlyWhenTheEmphasisIsMoreThanLight() {
        for (strength, expected) in [(AudioEffectStrength.light, AudioDownmixKind.dialogueFirst), (.medium, .voice), (.strong, .voice)] {
            let plan = AudioEffectPolicy.plan(Self.inputs(Self.content(6), Self.speakers, mode: .voice) { $0.settings.voiceStrength = strength })
            #expect(plan.downmix == expected, "\(strength)")
            #expect(plan.instances[.dmx] == AudioEffectRecipes.downmix(channels: 6, expected))
        }
        let plain = AudioEffectPolicy.plan(Self.inputs(Self.content(6), Self.speakers))
        #expect(plain.downmix == .dialogueFirst)
    }

    @Test func theInstancesCarryTheRecipeText() {
        let plan = AudioEffectPolicy.plan(Self.inputs(Self.content(6), Self.airPods, mode: .custom) {
            $0.settings.custom.night = .strong; $0.settings.custom.voice = .medium; $0.settings.custom.taste = .cinema; $0.settings.custom.loudness = .precise
        })
        #expect(plan.instances[.sur] == "sofalizer=sofa=/data/a.sofa:type=freq:gain=13.2:lfegain=-6,aformat=sample_rates=48000:channel_layouts=stereo")
        #expect(plan.instances[.mi] == AudioEffectRecipes.meter)
        #expect(plan.instances[.norm] == "loudnorm=I=-18:LRA=12:TP=-2.5,aresample=48000")
        #expect(plan.instances[.eq] == AudioEffectRecipes.taste(.cinema, bluetooth: true))
        #expect(plan.instances[.dev] == AudioEffectRecipes.deviceCurve(.bluetoothHeadphones))
        #expect(plan.instances[.voice] == AudioEffectRecipes.voice(.medium))
        #expect(plan.instances[.night] == AudioEffectRecipes.night(.strong))
        #expect(plan.instances[.lim] == AudioEffectRecipes.limiter(ceiling: 0.794))
        #expect(plan.targetLUFS == -18 && plan.delayTerms.isEmpty)
    }

    @Test func thePrecisePlanReturnsTheSourceRate() {
        let plan = AudioEffectPolicy.plan(Self.inputs(Self.content(2, rate: 44100), Self.speakers) { $0.settings.loudness = .precise })
        #expect(plan.instances[.norm] == "loudnorm=I=-18:LRA=12:TP=-2,aresample=44100")
    }

    @Test func theFallbackProviderWritesTheAmovieGraphForTheChannelCount() {
        let provider = AudioSurroundProvider.headphoneFallback(hrirByChannels: [6: "/d/h51.wav", 8: "/d/h71.wav"])
        let five = AudioEffectPolicy.plan(Self.inputs(Self.content(6), Self.wired, provider: provider))
        let seven = AudioEffectPolicy.plan(Self.inputs(Self.content(8), Self.wired, provider: provider))
        #expect(five.instances[.sur]?.contains("/d/h51.wav") == true && five.instances[.sur]?.contains("map=FL|FR|FC|LFE|BL|BR:") == true)
        #expect(seven.instances[.sur]?.contains("/d/h71.wav") == true && seven.instances[.sur]?.contains("|SL|SR:") == true)
    }

    @Test func outputChannelRequests() {
        func request(_ content: AudioContentFacts, _ device: AudioDeviceFacts?, mode: AudioEffectMode = .smart, edit: (inout AudioEffectInputs) -> Void = { _ in }) -> AudioChannelRequest? {
            AudioEffectPolicy.plan(Self.inputs(content, device, mode: mode, edit)).channels
        }
        #expect(request(Self.content(2), Self.speakers) == .stereo)
        #expect(request(Self.content(6), Self.airPods) == .stereo)
        #expect(request(Self.content(2), Self.wired) == .stereo)
        #expect(request(Self.content(6), Self.hdmi) == .autoSafe)
        #expect(request(Self.content(2), Self.hdmi) == .autoSafe)
        #expect(request(Self.content(2), Self.usb) == .autoSafe)
        #expect(request(Self.content(2), Self.unknown) == .autoSafe)
        #expect(request(Self.content(6), Self.usb) == .stereo, "a downmix to stereo was written")
        #expect(request(Self.content(6), Self.hdmiStereo) == .stereo)
        #expect(request(Self.content(6), Self.wired, mode: .original) == nil)
        #expect(request(Self.content(6), Self.wired) { $0.userChannelsAutomatic = false } == nil, "the user's own layout is not overridden")
    }

    @Test func theSurroundStateAndItsDisabledReasonsFollowTheDesignOrder() {
        func state(_ content: AudioContentFacts, _ device: AudioDeviceFacts?, provider: AudioSurroundProvider = AudioEffectPolicyTests.sofa, edit: (inout AudioEffectInputs) -> Void = { _ in }) -> AudioSurroundState {
            AudioEffectPolicy.plan(Self.inputs(content, device, mode: .custom, provider: provider, edit)).surround
        }
        #expect(state(Self.content(6), Self.wired) == .active)
        #expect(state(Self.content(6), Self.wired) { $0.settings.custom.surround = false } == .off)
        #expect(state(Self.content(6), Self.wired) { $0.systemSpatialActive = true } == .blocked(.systemSpatial))
        #expect(state(Self.content(6), Self.wired) { $0.systemSpatialActive = true; $0.settings.custom.surround = false } == .blocked(.systemSpatial), "the reason shows although the toggle is off")
        #expect(state(Self.content(6), Self.speakers) == .blocked(.notHeadphones))
        #expect(state(Self.content(2), Self.speakers) == .blocked(.notHeadphones), "device before channels, as the design orders them")
        #expect(state(Self.content(2), Self.wired) == .blocked(.stereoSource))
        #expect(state(Self.content(6), Self.wired, provider: .unavailable) == .blocked(.noProvider))
        #expect(state(Self.content(5), Self.wired) == .blocked(.unsupportedLayout))
        #expect(state(Self.content(6), Self.wired) { $0.userChannelsAutomatic = false } == .blocked(.userChannels))
        #expect(state(Self.content(6), Self.wired, provider: .unavailable) { $0.systemSpatialActive = true } == .blocked(.systemSpatial))
    }

    @Test func theDisabledReasonTexts() {
        #expect(AudioEffectPolicy.surroundBlockText(.systemSpatial, deviceName: "x") == "已在设置里打开「允许系统空间音频」，耳机环绕随之关闭。")
        #expect(AudioEffectPolicy.surroundBlockText(.notHeadphones, deviceName: "Mac 内置扬声器") == "只在耳机上可用。现在的输出是 Mac 内置扬声器。")
        #expect(AudioEffectPolicy.surroundBlockText(.stereoSource, deviceName: "x") == "当前是立体声，不需要环绕。")
        #expect(AudioEffectPolicy.surroundBlockText(.noProvider, deviceName: "x") == "缺少环绕数据文件，详见「设置 › 音频」。")
        #expect(AudioEffectPolicy.surroundBlockText(.userChannels, deviceName: "x") == "你指定了声道输出，环绕已停用。")
        #expect(AudioEffectPolicy.surroundBlockText(.unsupportedLayout, deviceName: "x") == "这个声道布局用不了环绕。")
        #expect(AudioEffectPolicy.liveLoudnessCaption == "直播用不了「精确」。你的选择留着，看普通视频时恢复。")
    }

    @Test func theCustomSeedIsWhatThePlanWasDoing() {
        let plan = AudioEffectPolicy.plan(Self.inputs(Self.content(6, .documentary), Self.airPods) { $0.settings.loudness = .strong })
        let seed = plan.customSeed
        #expect(seed.voice == .light && seed.night == .off && seed.loudness == .strong && seed.surround && seed.deviceCorrection && seed.taste == .off)
        let night = AudioEffectPolicy.plan(Self.inputs(Self.content(2), Self.speakers, mode: .night) { $0.settings.nightStrength = .strong })
        #expect(night.customSeed.night == .strong && night.customSeed.loudness == .off)
    }

    @Test func theChainOfAPlanRendersTheLabelledAfValue() {
        let plan = AudioEffectPolicy.plan(Self.inputs(Self.content(6), Self.speakers))
        let af = plan.chain.render(base: "")
        #expect(af.hasPrefix("@dmx:lavfi=[pan=stereo|FL=0.55*c0"))
        #expect(af.contains(",@mi:lavfi=[ebur128=metadata=1],@norm:lavfi=[dynaudnorm=") && af.hasSuffix(",@lim:lavfi=[alimiter=limit=0.891:level=0:attack=5:release=50:latency=1]"))
    }

    @Test func theMeterRunsInEveryModeButOriginalAndTheLimiterOnlyWithProcessing() {
        for mode in AudioEffectMode.allCases {
            let plan = AudioEffectPolicy.plan(Self.inputs(Self.content(2), Self.speakers, mode: mode))
            #expect(plan.meter == (mode != .original), "\(mode)")
            #expect((plan.instances[.lim] != nil) == plan.hasProcessing, "\(mode)")
        }
    }

    // MARK: Hysteresis

    @Test func theJumpVerdictHasHysteresis() {
        let enter = AudioEffectPolicy.jumpEnterSpread, leave = AudioEffectPolicy.jumpLeaveSpread
        #expect(leave < enter)
        func verdict(_ spread: Double?, _ was: Bool) -> Bool { AudioEffectPolicy.jumpIsLarge(spread.map { .init(spread: $0) }, wasLarge: was) }
        #expect(!verdict(enter - 0.1, false) && verdict(enter, false))
        #expect(verdict(leave, true) && !verdict(leave - 0.1, true))
        #expect(verdict(nil, true) && !verdict(nil, false), "no reading keeps the verdict")
        #expect(!verdict(.nan, false) && verdict(.nan, true))
        // A stream hovering around the entry value does not flap: feed the verdict back.
        var large = false, flips = 0
        for spread in [8.0, 9.2, 8.5, 9.1, 7.5, 8.8, 9.3, 8.0, 6.5, 7.0] {
            let next = verdict(spread, large)
            if next != large { flips += 1 }
            large = next
        }
        #expect(flips == 1, "one switch to fast balance, no flapping: \(flips)")
    }

    @Test func theJumpVerdictIsRememberedOnlyWhileLive() {
        let file = AudioEffectPolicy.plan(Self.inputs(Self.content(2), Self.speakers) { $0.measured = .init(spread: 20); $0.jumpWasLarge = true })
        #expect(!file.jumpIsLarge && file.loudness == .light, "a file is never judged jumpy")
    }

    // MARK: Words

    @Test func hudLines() {
        let plan = AudioEffectPolicy.plan(Self.inputs(Self.content(6), Self.airPods))
        #expect(AudioEffectPolicy.hudEffect(mode: .smart, plan: plan, device: Self.airPods) == "智能 · 耳机环绕 + 轻度音量平衡 · AirPods Pro（蓝牙）")
        #expect(AudioEffectPolicy.hudEffect(mode: .smart, plan: plan, device: nil) == "智能 · 耳机环绕 + 轻度音量平衡")
        var passthrough = Self.inputs(Self.content(6), Self.hdmi); passthrough.passthrough = true
        #expect(AudioEffectPolicy.hudEffect(mode: .smart, plan: AudioEffectPolicy.plan(passthrough), device: Self.hdmi) == "直通中，不处理")
        var system = Self.inputs(Self.content(6), Self.speakers); system.engine = .avfoundation
        #expect(AudioEffectPolicy.hudEffect(mode: .smart, plan: AudioEffectPolicy.plan(system), device: Self.speakers) == "系统内核 · 只有均衡器 · Mac 内置扬声器（内置）")
        let original = AudioEffectPolicy.plan(Self.inputs(Self.content(2), Self.wired, mode: .original))
        #expect(AudioEffectPolicy.hudEffect(mode: .original, plan: original, device: Self.wired) == "原声 · 不做处理 · 有线耳机（有线）")
    }

    @Test func hudDelayAndLoudness() {
        #expect(AudioEffectPolicy.hudDeviceDelay(0) == nil && AudioEffectPolicy.hudDeviceDelay(0.001) == nil)
        #expect(AudioEffectPolicy.hudDeviceDelay(0.2) == "设备延迟 +0.20 s" && AudioEffectPolicy.hudDeviceDelay(-0.05) == "设备延迟 -0.05 s")
        let measured = AudioMeasuredLoudness(shortTerm: -23.44, spread: 4.2)
        #expect(AudioEffectPolicy.hudLoudness(measured: measured, target: -18, paused: false, passthrough: false) == "-23.4 LUFS（短时） · 目标 -18 · 起伏 4 LU")
        #expect(AudioEffectPolicy.hudLoudness(measured: measured, target: nil, paused: false, passthrough: false) == "-23.4 LUFS（短时） · 起伏 4 LU")
        #expect(AudioEffectPolicy.hudLoudness(measured: measured, target: -18, paused: true, passthrough: false) == "暂停时不测量")
        #expect(AudioEffectPolicy.hudLoudness(measured: measured, target: -18, paused: false, passthrough: true) == "—")
        #expect(AudioEffectPolicy.hudLoudness(measured: nil, target: nil, paused: false, passthrough: false) == "—")
    }

    @Test func levelWordsAreRelativeToTheTarget() {
        let words = [-40.0, -28, -22, -18, -14, -7, -1].map { AudioEffectPolicy.levelWord(measured: $0, target: -18) }
        #expect(words == ["很小", "偏小", "适中", "适中", "适中", "偏大", "很大"])
        #expect(AudioEffectPolicy.levelWord(measured: -30, target: -18) == "偏小" && AudioEffectPolicy.levelWord(measured: -31, target: -18) == "很小")
    }

    @Test func theJumpChipAppearsAtTheEntryThreshold() {
        #expect(!AudioEffectPolicy.showsJumpChip(nil) && !AudioEffectPolicy.showsJumpChip(.init(spread: 8.9)) && AudioEffectPolicy.showsJumpChip(.init(spread: 9)))
    }

    @Test func classAndTransportNames() {
        #expect(AudioDeviceClass.allCases.map(\.title) == ["内置扬声器", "有线耳机", "蓝牙耳机", "AirPods", "外接音箱或功放", "AirPlay", "其他"])
        #expect(Self.wired.transportTitle == "有线" && Self.speakers.transportTitle == "内置" && Self.airPods.transportTitle == "蓝牙")
        #expect(Self.hdmi.transportTitle == "HDMI" && Self.usb.transportTitle == "USB" && Self.airPlay.transportTitle == "AirPlay" && Self.unknown.transportTitle == "其他")
    }
}
