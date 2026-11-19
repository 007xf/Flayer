import Foundation

// The words of the audio-effect feature: the status line ("当前：…" is added by the view), its parts and
// reasons (the fixed vocabulary of audio-ui-design 1.8), the short HUD forms and the loudness readout words.
// The format is the picture side's, `<parts joined by ' + '>（<reasons joined by '、'>）`; the limiter is never
// named. Source strings are Simplified Chinese through `FL(...)`, exactly as the design writes them.

/// What the plan is doing, one phrase each.
public enum AudioEffectPart: Equatable, Sendable {
    case surround, dialogueDownmix, speakerCurve, headphoneCurve
    case loudness(AudioLoudnessStrategy)
    case voice(AudioEffectStrength), night(AudioEffectStrength)
    /// The channels go to the device untouched (HDMI receiver); `layout` is "5.1" and the like.
    case passThrough(layout: String)
    case none, custom

    public var text: String {
        switch self {
        case .surround: return FL("耳机环绕")
        case .dialogueDownmix: return FL("对白优先的立体声")
        case .speakerCurve: return FL("扬声器曲线")
        case .headphoneCurve: return FL("耳机曲线")
        case .loudness(let strategy):
            switch strategy {
            case .light, .off: return FL("轻度音量平衡")
            case .strong: return FL("快速音量平衡")
            case .precise: return FL("精确音量平衡")
            }
        case .voice(let strength): return FL("人声增强（\(strength.title)）")
        case .night(let strength): return FL("夜间压缩（\(strength.title)）")
        case .passThrough(let layout): return FL("保持 \(layout) 声道原样输出")
        case .none: return FL("不做处理")
        case .custom: return FL("按下面的设置")
        }
    }
}

/// Why the plan looks the way it does.
public enum AudioEffectReason: Equatable, Sendable {
    /// The device's own name, verbatim (a name the user edited is shown as edited).
    case device(String)
    case hdmiDevice, unknownDevice
    /// "5.1 声道电影" (`film`) or "5.1 声道".
    case layout(String, film: Bool)
    /// In the vocabulary of the design; the policy does not produce it (no example line shows it).
    case stereo
    case music, animation, documentary
    case liveJumps, bluetoothConservative, surroundUnavailable, multichannelDirect
    /// Music left alone by the automatic loudness and voice choices.
    case noLoudnessVoice
    /// 夜间 or 人声 chosen on music.
    case musicNeedsNoEffect
    /// 原声 with a remembered device offset.
    case delayOnly
    /// 精确 on a live stream.
    case loudnessFellBack, liveCannotAnalyse

    public var text: String {
        switch self {
        case .device(let name): return name
        case .hdmiDevice: return FL("HDMI 外接设备")
        case .unknownDevice: return FL("没认出这台设备，按通用设备处理")
        case .layout(let layout, let film): return film ? FL("\(layout) 声道电影") : FL("\(layout) 声道")
        case .stereo: return FL("立体声")
        case .music: return FL("识别为音乐")
        case .animation: return FL("识别为动画")
        case .documentary: return FL("识别为纪录片")
        case .liveJumps: return FL("直播音量起伏大")
        case .bluetoothConservative: return FL("蓝牙用保守设置")
        case .surroundUnavailable: return FL("耳机环绕不可用")
        case .multichannelDirect: return FL("多声道直接交给设备")
        case .noLoudnessVoice: return FL("不调音量和人声")
        case .musicNeedsNoEffect: return FL("音乐通常不需要")
        case .delayOnly: return FL("只保留这台设备的延迟设置")
        case .loudnessFellBack: return FL("音量标准化改用「强」")
        case .liveCannotAnalyse: return FL("直播不能提前分析")
        }
    }
}

extension AudioEffectPolicy {
    /// `<active>（<reasons>）`, or just `<active>` without reasons.
    static func statusLine(active: String, reasons: [AudioEffectReason]) -> String {
        let why = reasons.map(\.text)
        guard !why.isEmpty else { return active }
        return FL("\(active)（\(why.joined(separator: FL("、")))）")
    }

    /// The status of an interface that has no plan yet (no media).
    public static var waitingText: String { FL("等待片源信息", context: "audio") }

    /// The text of the disabled reason under the headphone-surround toggle (every block has a line).
    public static func surroundBlockText(_ block: AudioSurroundBlock, deviceName: String) -> String? {
        switch block {
        case .systemSpatial: return FL("已在设置里打开「允许系统空间音频」，耳机环绕随之关闭。")
        case .notHeadphones: return FL("只在耳机上可用。现在的输出是 \(verbatim: deviceName)。")
        case .stereoSource: return FL("当前是立体声，不需要环绕。")
        case .noProvider: return FL("缺少环绕数据文件，详见「设置 › 音频」。")
        case .unsupportedLayout: return FL("这个声道布局用不了环绕。")
        case .userChannels: return FL("你指定了声道输出，环绕已停用。")
        }
    }

    /// The caption under the loudness row while a live stream plays.
    public static var liveLoudnessCaption: String { FL("直播用不了「精确」。你的选择留着，看普通视频时恢复。") }

    // MARK: HUD

    /// Structured pieces of the HUD 音效 row before `" · "` separators are inserted: mode, what is active and the device.
    public static func hudEffectPieces(mode: AudioEffectMode, plan: AudioEffectPlan, device: AudioDeviceFacts?) -> [String] {
        let deviceText = device.map { $0.hudText }
        switch plan.unavailable {
        case .passthrough?: return [FL("直通中，不处理")]
        case .avfoundation?: return [FL("系统内核"), FL("只有均衡器")] + [deviceText].compactMap { $0 }
        case nil: return [mode.title, plan.activeText] + [deviceText].compactMap { $0 }
        }
    }

    /// The HUD 音效 row: mode, what is active and the device. Passthrough and the system engine have their own words.
    public static func hudEffect(mode: AudioEffectMode, plan: AudioEffectPlan, device: AudioDeviceFacts?) -> String {
        hudEffectPieces(mode: mode, plan: plan, device: device).joined(separator: " · ")
    }

    /// The device part of the 同步 row: shown only when the offset is not zero.
    public static func hudDeviceDelay(_ seconds: Double) -> String? {
        abs(seconds) < 0.005 ? nil : FL("设备延迟 \(FlayerL10n.decimal("%+.2f", seconds)) s")
    }

    /// The HUD 音频延迟 piece: the user's own delay and the device's remembered offset added up (the inspector shows them apart, the HUD
    /// says what the sound is held back by in all); nil when both are zero.
    public static func hudAudioDelay(user: Double, deviceOffset: Double) -> String? {
        let device = abs(deviceOffset) < 0.005 ? 0 : deviceOffset
        guard user != 0 || device != 0 else { return nil }
        return FlayerL10n.decimal(FL("音频延迟 %+.2f s"), user + device)
    }

    /// Structured pieces of the HUD 响度 row (mpv only) before `" · "` separators are inserted.
    public static func hudLoudnessPieces(measured: AudioMeasuredLoudness?, target: Double?, paused: Bool, passthrough: Bool) -> [String] {
        if passthrough { return ["—"] }
        if paused { return [FL("暂停时不测量")] }
        var items: [String] = []
        if let value = measured?.shortTerm, value.isFinite { items.append(FL("\(FlayerL10n.decimal("%.1f", value)) LUFS（短时）")) }
        if let target { items.append(FL("目标 \(FlayerL10n.decimal("%.0f", target))")) }
        if let spread = measured?.spread, spread.isFinite { items.append(FL("起伏 \(FlayerL10n.decimal("%.0f", spread)) LU")) }
        return items.isEmpty ? ["—"] : items
    }

    /// The HUD 响度 row (mpv only): "-23.4 LUFS（短时） · 目标 -18 · 起伏 4 LU", paused, or a dash.
    public static func hudLoudness(measured: AudioMeasuredLoudness?, target: Double?, paused: Bool, passthrough: Bool) -> String {
        hudLoudnessPieces(measured: measured, target: target, paused: paused, passthrough: passthrough).joined(separator: " · ")
    }

    // MARK: Loudness readout

    /// The level word relative to the target: 很小 below -12 LU, 偏小 to -5, 适中 within 5, 偏大 to 12, 很大 above.
    public static func levelWord(measured: Double, target: Double) -> String {
        let delta = measured - target
        if delta < -12 { return FL("很小") }
        if delta < -5 { return FL("偏小") }
        if delta <= 5 { return FL("适中") }
        if delta <= 12 { return FL("偏大") }
        return FL("很大")
    }

    /// Whether the readout shows the 起伏大 chip: the spread is past the live-jump entry threshold.
    public static func showsJumpChip(_ measured: AudioMeasuredLoudness?) -> Bool {
        guard let spread = measured?.spread, spread.isFinite else { return false }
        return spread >= jumpEnterSpread
    }
}

extension AudioDeviceClass {
    /// The class name of the device menu and the `识别为 …` caption.
    public var title: String {
        switch self {
        case .builtInSpeakers: return FL("内置扬声器")
        case .wiredHeadphones: return FL("有线耳机")
        case .bluetoothHeadphones: return FL("蓝牙耳机")
        case .airPods: return "AirPods"
        case .externalSpeakers: return FL("外接音箱或功放")
        case .airPlay: return "AirPlay"
        case .unknown: return FL("其他")
        }
    }
}

extension AudioDeviceFacts {
    /// "蓝牙", "有线", "内置", "USB", "HDMI", "DisplayPort", "AirPlay", "其他".
    public var transportTitle: String {
        switch transport {
        case .bluetooth, .bluetoothLE: return FL("蓝牙")
        case .builtIn: return deviceClass == .wiredHeadphones ? FL("有线") : FL("内置")
        case .usb: return "USB"
        case .hdmi: return "HDMI"
        case .displayPort: return "DisplayPort"
        case .airPlay: return "AirPlay"
        case .other, .aggregate, .virtual: return FL("其他")
        }
    }

    /// "Mac 内置扬声器（内置）": the device part of the HUD row.
    var hudText: String { FL("\(verbatim: name.isEmpty ? deviceClass.title : name)（\(transportTitle)）") }
}
