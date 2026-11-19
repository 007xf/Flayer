import Foundation

// Smart audio-effect selection, the pure half: the inputs describe the user's choices, the output device,
// the content, the engine and the measured loudness; the plan says which labelled filter instances to run
// with which parameters, what `audio-channels` to ask for and why. No AppKit, no mpv, no clock: the same
// inputs always give the same plan. The applier (controller) comes in a later stage. Mirrors
// `PictureEffectPolicy` (audio-spec section 1).
//
// Two layers, one function. The device layer says what the output can and should do (headphone surround only
// on headphones, a class curve, Bluetooth ceilings, multichannel passed through to HDMI); the content layer
// says what the programme needs (stereo or 5.1/7.1, music, live, measured jumps). A layer may only make the
// result more conservative: every cap removes or softens something and appends a reason, nothing a layer adds
// can undo what the other layer withheld.

/// The engines that have no `af` chain, and passthrough: the plan is empty and the status text says why.
public enum AudioEffectUnavailable: String, Equatable, Sendable {
    case passthrough, avfoundation
}

/// Where the headphone surround comes from. The caller checks that the file exists and that the filter exists
/// in the loaded runtime; a missing file would kill the audio of the file, so nothing here guesses.
public enum AudioSurroundProvider: Equatable, Sendable {
    /// `sofalizer` with this SOFA file.
    case sofalizer(sofaPath: String)
    /// The `headphone` filter with one multichannel HRIR WAV per channel count (6 and 8): consecutive left/right
    /// pairs in FFmpeg channel order. A single file per layout, as the policy tests and tools make it.
    case headphoneFallback(hrirByChannels: [Int: String])
    /// The `headphone` filter with one stereo HRIR WAV per speaker, by FFmpeg channel name (`FL`, `FR`, `FC`, `BL`,
    /// `BR`, `SL`, `SR`): what the data folder's `hrir/` holds. 5.1 needs the first five, 7.1 all seven.
    case headphoneSpeakers(files: [String: String])
    case unavailable

    /// The speakers whose files a layout needs (the LFE is not convolved, so it has no file of its own).
    static func requiredSpeakers(channels: Int) -> [String]? {
        switch channels {
        case 6: return ["FL", "FR", "FC", "BL", "BR"]
        case 8: return ["FL", "FR", "FC", "BL", "BR", "SL", "SR"]
        default: return nil
        }
    }

    func serves(channels: Int) -> Bool {
        switch self {
        case .sofalizer: return channels == 6 || channels == 8
        case .headphoneFallback(let files): return files[channels] != nil && (channels == 6 || channels == 8)
        case .headphoneSpeakers(let files):
            guard let required = Self.requiredSpeakers(channels: channels) else { return false }
            return required.allSatisfy { files[$0] != nil }
        case .unavailable: return false
        }
    }
}

/// Why headphone surround cannot run now. The first four are the disabled reasons of audio-ui-design 1.6,
/// in the order the design lists them; the last two have no line of their own in the design.
public enum AudioSurroundBlock: String, Equatable, Sendable {
    case systemSpatial, notHeadphones, stereoSource, noProvider
    /// A channel count other than 6 or 8 (the surround data covers 5.1 and 7.1 only).
    case unsupportedLayout
    /// The user chose an output layout of their own: it rules.
    case userChannels
}

public enum AudioSurroundState: Equatable, Sendable {
    case active
    /// Allowed, but switched off (by the user or by the mode).
    case off
    case blocked(AudioSurroundBlock)
}

/// What `audio-channels` is asked for. nil in the plan: leave the user's setting alone.
public enum AudioChannelRequest: String, Equatable, Sendable {
    case stereo
    /// mpv's `auto-safe`: the device's preferred layout.
    case autoSafe
}

/// A term the plan adds to the audio delay (a filter that shifts the content in time).
public struct AudioDelayTerm: Equatable, Sendable {
    public var label: AudioChainLabel
    public var seconds: Double
}

public struct AudioEffectInputs: Equatable, Sendable {
    public var settings = AudioEffectSettings()
    /// nil until the device is known: planned as a generic unknown device.
    public var device: AudioDeviceFacts?
    public var content: AudioContentFacts
    public var engine: FlayerEngineKind = .mpv
    public var passthrough = false
    /// The user's output-layout setting is 自动. A layout of their own rules over every channel decision here.
    public var userChannelsAutomatic = true
    /// The system spatial mode is in charge of this output (AVPlayer line); the plan then withholds surround.
    public var systemSpatialActive = false
    /// The per-device memory of the surround toggle for the current device (nil: no override).
    public var deviceSurroundOverride: Bool?
    public var surroundProvider: AudioSurroundProvider = .unavailable
    /// The meter's summary (nil until the meter has read something).
    public var measured: AudioMeasuredLoudness?
    /// Whether the previous plan judged the live level jumps large (hysteresis: the entry and exit thresholds differ).
    public var jumpWasLarge = false
    /// The remembered delay offset of the device in seconds (only used to word the status of 原声).
    public var deviceDelayOffset = 0.0

    public init(content: AudioContentFacts, settings: AudioEffectSettings = AudioEffectSettings(), device: AudioDeviceFacts? = nil) {
        self.content = content; self.settings = settings; self.device = device
    }
}

public struct AudioEffectPlan: Equatable, Sendable {
    /// The graph of each labelled instance (without mpv quoting); the labels are in chain order.
    public var instances: [AudioChainLabel: String]
    public var surround: AudioSurroundState
    public var downmix: AudioDownmixKind
    public var loudness: AudioLoudnessStrategy
    /// nil: the plan has no limiter (nothing it runs changes the level).
    public var limiterCeiling: Double?
    /// nil: leave the user's `audio-channels` alone.
    public var channels: AudioChannelRequest?
    public var delayTerms: [AudioDelayTerm]
    /// Whether the loudness meter (`@mi`) runs.
    public var meter: Bool
    /// The level the loudness recipes aim at, nil when no loudness strategy runs.
    public var targetLUFS: Double?
    /// The live level jumps were judged large (feed back as `AudioEffectInputs.jumpWasLarge`).
    public var jumpIsLarge: Bool
    /// Night and voice as applied, the taste and curve as applied (the seed of the custom mode).
    public var night: AudioEffectStrength?
    public var voice: AudioEffectStrength?
    public var taste: AudioTasteEQ
    public var curve: AudioDeviceCurve?
    public var surroundWanted: Bool
    public var curveWanted: Bool
    public var unavailable: AudioEffectUnavailable?
    public var parts: [AudioEffectPart]
    public var reasons: [AudioEffectReason]
    /// What is active, without the reasons: "耳机环绕 + 轻度音量平衡".
    public var activeText: String
    /// One localized line: what is active, and why ("当前：" is added by the view).
    public var statusLine: String

    /// Whether any instance processes audio (the meter alone does not).
    public var hasProcessing: Bool { instances.keys.contains { $0 != .mi } }

    /// The instances as chain entries, ready for `PlaybackCoordinator.setAudioInstance`.
    public var chain: AudioFilterChain {
        var chain = AudioFilterChain()
        for (label, graph) in instances { chain.set(label, graph: graph) }
        return chain
    }

    /// The values the custom mode starts from when the user edits a dimension while another mode runs
    /// (audio-ui-design 1.4: seeded with the plan's current values).
    public var customSeed: AudioCustomEffects {
        var seed = AudioCustomEffects()
        seed.taste = taste
        seed.night = AudioEffectLevel(night)
        seed.voice = AudioEffectLevel(voice)
        switch loudness {
        case .off: seed.loudness = .off
        case .light: seed.loudness = .light
        case .strong: seed.loudness = .strong
        case .precise: seed.loudness = .precise
        }
        seed.surround = surroundWanted
        seed.deviceCorrection = curveWanted
        return seed
    }
}

public enum AudioEffectPolicy {
    // MARK: Thresholds
    // Heuristics of this design, set from the stepped-noise measurements of audio-08 (4.4); none is a
    // standard. Change them together with their tests.

    /// A live stream whose short-term loudness varies by at least this many LU counts as jumpy (fast balance).
    static let jumpEnterSpread = 9.0
    /// It counts as calm again below this (hysteresis: a stream hovering around the entry value does not flap).
    static let jumpLeaveSpread = 6.0

    // MARK: Plan

    public static func plan(_ i: AudioEffectInputs) -> AudioEffectPlan {
        if i.engine == .avfoundation { return unavailablePlan(.avfoundation) }
        if i.passthrough { return unavailablePlan(.passthrough) }

        let settings = i.settings, mode = settings.mode
        let device = i.device ?? .unknown, cls = device.deviceClass
        let content = i.content, n = content.channelCount, kind = content.kind
        let bluetooth = device.isBluetooth
        let hasSurroundChoice = i.deviceSurroundOverride ?? (mode == .custom ? settings.custom.surround : settings.surround)

        // The surround state does not depend on the mode: the custom row shows its disabled reason in any case.
        let block = surroundBlock(i, cls: cls, channels: n)
        if mode == .original {
            return originalPlan(i, device: device, surround: block.map { .blocked($0) } ?? .off)
        }

        // MARK: Device layer: what the output allows
        let channelsLeftAlone = n > 2 && (device.acceptsMultichannel || !i.userChannelsAutomatic)
        let multichannelDirect = n > 2 && i.userChannelsAutomatic && device.acceptsMultichannel
        let surroundApplied = block == nil && hasSurroundChoice
        let surroundState: AudioSurroundState = block.map { .blocked($0) } ?? (hasSurroundChoice ? .active : .off)
        // Stereo reaches the effects when the source is stereo or mono, or a downmix / surround makes it so.
        let downmixable = n == 6 || n == 8
        let dmxApplied = !surroundApplied && n > 2 && !channelsLeftAlone && downmixable
        let stereoBeforeEffects = n <= 2 || surroundApplied || dmxApplied

        // MARK: Mode: what is asked for
        var wantNight: AudioEffectStrength?, wantVoice: AudioEffectStrength?, wantTaste = AudioTasteEQ.off
        var wantCurve = true, choice = settings.loudness
        var voiceFromKind: AudioContentKind?
        switch mode {
        case .smart:
            if kind == .documentary || kind == .animation { wantVoice = .light; voiceFromKind = kind }
        case .night: wantNight = settings.nightStrength
        case .voice: wantVoice = settings.voiceStrength
        case .custom:
            wantNight = settings.custom.night.strength; wantVoice = settings.custom.voice.strength
            wantTaste = settings.custom.taste; wantCurve = settings.custom.deviceCorrection
            choice = settings.custom.loudness == .automatic ? .off : settings.custom.loudness
        case .original: break
        }

        // MARK: Content layer: what the programme allows
        var skippedForMusic = false
        if kind == .music, mode == .night || mode == .voice {
            skippedForMusic = (wantNight != nil || wantVoice != nil)
            wantNight = nil; wantVoice = nil
        }
        // Compressing or emphasising more than two channels would add peaks after the limiter once mpv downmixes.
        if !stereoBeforeEffects { wantNight = nil; wantVoice = nil }

        // Loudness.
        var loudness = AudioLoudnessStrategy.off
        var liveJumps = false, fellBack = false, musicLeftAlone = false
        let jumpLarge = content.isLive && jumpIsLarge(i.measured, wasLarge: i.jumpWasLarge)
        switch choice {
        case .automatic:
            if mode == .smart {
                if kind == .music { musicLeftAlone = true }
                else if channelsLeftAlone { /* multichannel direct: only explicit choices run */ }
                else if content.isLive { loudness = jumpLarge ? .strong : .light; liveJumps = jumpLarge }
                else { loudness = .light }
            }
        case .off: break
        case .light: loudness = .light
        case .strong: loudness = .strong
        case .precise:
            if content.isLive { loudness = .strong; fellBack = true } else { loudness = .precise }
        }

        // Voice downmix variant: the centre is raised only when the voice emphasis is more than light.
        var downmix = AudioDownmixKind.none
        if dmxApplied { downmix = (wantVoice == .medium || wantVoice == .strong) ? .voice : .dialogueFirst }

        // Device curve. The headphone curve is a stereo-content thing in the automatic modes: multichannel
        // content on headphones goes through the surround or the dialogue downmix, which already shape the
        // sound; the custom mode applies what the user switched on.
        var curve: AudioDeviceCurve?
        if wantCurve {
            switch cls {
            case .builtInSpeakers: curve = .builtInSpeakers
            case .wiredHeadphones: if mode == .custom || n <= 2 { curve = .headphones }
            case .bluetoothHeadphones, .airPods: if mode == .custom || n <= 2 { curve = .bluetoothHeadphones }
            case .externalSpeakers, .airPlay, .unknown: break
            }
        }

        // MARK: Instances
        var instances: [AudioChainLabel: String] = [:]
        if surroundApplied, let graph = surroundGraph(i.surroundProvider, channels: n, sampleRate: content.sampleRate) { instances[.sur] = graph }
        else if let graph = AudioEffectRecipes.downmix(channels: n, downmix) { instances[.dmx] = graph }
        let surroundRunning = instances[.sur] != nil
        instances[.mi] = AudioEffectRecipes.meter
        if let graph = AudioEffectRecipes.loudness(loudness, bluetooth: bluetooth, sampleRate: content.sampleRate) { instances[.norm] = graph }
        if let graph = AudioEffectRecipes.taste(wantTaste, bluetooth: bluetooth) { instances[.eq] = graph }
        if let curve { instances[.dev] = AudioEffectRecipes.deviceCurve(curve) }
        if let wantVoice { instances[.voice] = AudioEffectRecipes.voice(wantVoice) }
        if let wantNight { instances[.night] = AudioEffectRecipes.night(wantNight) }
        let processing = instances.keys.contains { $0 != .mi }
        let ceiling = bluetooth ? AudioEffectRecipes.limiterCeilingBluetooth : AudioEffectRecipes.limiterCeiling
        if processing { instances[.lim] = AudioEffectRecipes.limiter(ceiling: ceiling) }

        let delayTerms = instances.keys.sorted().compactMap { label -> AudioDelayTerm? in
            let shift = AudioEffectRecipes.contentShift(of: label)
            return shift == 0 ? nil : AudioDelayTerm(label: label, seconds: shift)
        }

        // MARK: Output channels
        var request: AudioChannelRequest?
        if i.userChannelsAutomatic {
            request = (surroundRunning || dmxApplied || cls.isHeadphone || cls == .builtInSpeakers) && !multichannelDirect ? .stereo : .autoSafe
        }

        // MARK: Status
        var parts: [AudioEffectPart] = []
        if mode == .custom {
            parts = [.custom]
        } else {
            if let wantVoice, instances[.voice] != nil { parts.append(.voice(wantVoice)) }
            if let wantNight, instances[.night] != nil { parts.append(.night(wantNight)) }
            if surroundRunning { parts.append(.surround) }
            else if dmxApplied { parts.append(.dialogueDownmix) }
            else if multichannelDirect { parts.append(.passThrough(layout: content.layoutLabel)) }
            if let curve { parts.append(curve == .builtInSpeakers ? .speakerCurve : .headphoneCurve) }
            if loudness != .off { parts.append(.loudness(loudness)) }
            if parts.isEmpty { parts = [.none] }
        }

        var reasons: [AudioEffectReason] = []
        switch cls {
        case _ where device.transport.isDisplayLink && cls == .externalSpeakers: reasons.append(.hdmiDevice)
        case .unknown: reasons.append(.unknownDevice)
        default: reasons.append(.device(device.name.isEmpty ? cls.title : device.name))
        }
        // The custom line names only the device and its limits: the rows below it say what the user chose.
        if mode != .custom, surroundRunning || dmxApplied { reasons.append(.layout(content.layoutLabel, film: kind == .film)) }
        if mode == .smart, let voiceFromKind, instances[.voice] != nil { reasons.append(voiceFromKind == .animation ? .animation : .documentary) }
        if musicLeftAlone { reasons.append(.music); reasons.append(.noLoudnessVoice) }
        if skippedForMusic { reasons.append(.musicNeedsNoEffect) }
        if liveJumps { reasons.append(.liveJumps) }
        if fellBack { reasons.append(.loudnessFellBack); reasons.append(.liveCannotAnalyse) }
        if bluetooth, processing { reasons.append(.bluetoothConservative) }
        if block == .noProvider, hasSurroundChoice { reasons.append(.surroundUnavailable) }
        if multichannelDirect { reasons.append(.multichannelDirect) }

        let active = parts.map(\.text).joined(separator: " + ")
        return AudioEffectPlan(
            instances: instances, surround: surroundState, downmix: downmix, loudness: loudness,
            limiterCeiling: processing ? ceiling : nil, channels: request, delayTerms: delayTerms, meter: true,
            targetLUFS: loudness == .off ? nil : AudioEffectRecipes.nominalTargetLUFS, jumpIsLarge: jumpLarge,
            night: instances[.night] != nil ? wantNight : nil, voice: instances[.voice] != nil ? wantVoice : nil,
            taste: instances[.eq] != nil ? wantTaste : .off, curve: curve, surroundWanted: hasSurroundChoice, curveWanted: wantCurve,
            unavailable: nil, parts: parts, reasons: reasons, activeText: active, statusLine: statusLine(active: active, reasons: reasons))
    }

    // MARK: Pieces

    /// Why headphone surround cannot run, in the order of the design; nil when nothing blocks it.
    static func surroundBlock(_ i: AudioEffectInputs, cls: AudioDeviceClass, channels n: Int) -> AudioSurroundBlock? {
        if i.systemSpatialActive { return .systemSpatial }
        if !cls.isHeadphone { return .notHeadphones }
        if n <= 2 { return .stereoSource }
        if n != 6 && n != 8 { return .unsupportedLayout }
        if !i.userChannelsAutomatic { return .userChannels }
        if !i.surroundProvider.serves(channels: n) { return .noProvider }
        return nil
    }

    static func surroundGraph(_ provider: AudioSurroundProvider, channels: Int, sampleRate: Int) -> String? {
        switch provider {
        case .sofalizer(let path): return AudioEffectRecipes.sofalizer(channels: channels, sofaPath: path, sampleRate: sampleRate)
        case .headphoneFallback(let files):
            return files[channels].flatMap { AudioEffectRecipes.headphoneFallback(channels: channels, hrirPath: $0, sampleRate: sampleRate) }
        case .headphoneSpeakers(let files): return AudioEffectRecipes.headphoneSpeakers(channels: channels, files: files, sampleRate: sampleRate)
        case .unavailable: return nil
        }
    }

    /// Whether live level jumps count as large, with hysteresis. An unknown spread keeps the previous verdict.
    static func jumpIsLarge(_ measured: AudioMeasuredLoudness?, wasLarge: Bool) -> Bool {
        guard let spread = measured?.spread, spread.isFinite else { return wasLarge }
        return wasLarge ? spread >= jumpLeaveSpread : spread >= jumpEnterSpread
    }

    private static func originalPlan(_ i: AudioEffectInputs, device: AudioDeviceFacts, surround: AudioSurroundState) -> AudioEffectPlan {
        var reasons: [AudioEffectReason] = []
        if abs(i.deviceDelayOffset) >= 0.005 { reasons.append(.delayOnly) }
        let active = AudioEffectPart.none.text
        return AudioEffectPlan(
            instances: [:], surround: surround, downmix: .none, loudness: .off, limiterCeiling: nil, channels: nil, delayTerms: [],
            meter: false, targetLUFS: nil, jumpIsLarge: false, night: nil, voice: nil, taste: .off, curve: nil,
            surroundWanted: i.deviceSurroundOverride ?? i.settings.surround, curveWanted: true, unavailable: nil,
            parts: [.none], reasons: reasons, activeText: active, statusLine: statusLine(active: active, reasons: reasons))
    }

    private static func unavailablePlan(_ why: AudioEffectUnavailable) -> AudioEffectPlan {
        let text = why == .passthrough ? FL("音频直通已打开，声音原样交给外部解码器，音效不可用。")
                                       : FL("系统 AVFoundation 内核只能用均衡器。HDR 片源默认用这个内核播放。")
        return AudioEffectPlan(
            instances: [:], surround: .off, downmix: .none, loudness: .off, limiterCeiling: nil, channels: nil, delayTerms: [],
            meter: false, targetLUFS: nil, jumpIsLarge: false, night: nil, voice: nil, taste: .off, curve: nil,
            surroundWanted: false, curveWanted: false, unavailable: why, parts: [], reasons: [], activeText: text, statusLine: text)
    }
}
