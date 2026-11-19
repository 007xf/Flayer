import Foundation

// The persisted choices of the audio-effect feature (sound modes). Not part of `FlayerContract`:
// `FlayerAudioSettings` is frozen, so everything new lives here and is stored inside `FlayerPreferences`
// beside `pictureEffects`. Decoding is tolerant: a missing key or an unknown raw value falls back to the
// default, so a preferences file written before this feature existed decodes to the defaults.

/// How the audio effects are chosen. `original` is no processing by this feature; `custom` is the user's own
/// choice for every dimension. Same shape as `PictureEffectMode`.
public enum AudioEffectMode: String, Codable, CaseIterable, Sendable {
    case smart, original, night, voice, custom

    public var title: String {
        switch self {
        case .smart: return FL("智能")
        case .original: return FL("原声")
        case .night: return FL("夜间")
        case .voice: return FL("人声", context: "audio effect")
        case .custom: return FL("自定义")
        }
    }
}

/// The strength of night compression or voice emphasis (the per-mode parameter of 夜间 and 人声).
public enum AudioEffectStrength: String, Codable, CaseIterable, Sendable {
    case light, medium, strong

    public var title: String {
        switch self {
        case .light: return FL("轻", context: "strength")
        case .medium: return FL("中", context: "strength")
        case .strong: return FL("强", context: "strength")
        }
    }
}

/// A custom dimension that can also be switched off (night, voice).
public enum AudioEffectLevel: String, Codable, CaseIterable, Sendable {
    case off, light, medium, strong

    public var title: String {
        switch self {
        case .off: return FL("关", context: "off, short")
        case .light: return AudioEffectStrength.light.title
        case .medium: return AudioEffectStrength.medium.title
        case .strong: return AudioEffectStrength.strong.title
        }
    }

    public var strength: AudioEffectStrength? {
        switch self {
        case .off: return nil
        case .light: return .light
        case .medium: return .medium
        case .strong: return .strong
        }
    }

    public init(_ strength: AudioEffectStrength?) {
        switch strength {
        case nil: self = .off
        case .light?: self = .light
        case .medium?: self = .medium
        case .strong?: self = .strong
        }
    }
}

/// The taste equaliser (`@eq`): the four presets of the custom mode.
public enum AudioTasteEQ: String, Codable, CaseIterable, Sendable {
    case off, bassBoost, bright, warm, cinema

    public var title: String {
        switch self {
        case .off: return FL("关闭")
        case .bassBoost: return FL("低音加强")
        case .bright: return FL("明亮")
        case .warm: return FL("温暖")
        case .cinema: return FL("影院")
        }
    }
}

/// The loudness choice. `automatic` lets the smart mode decide; every other value is the user's explicit
/// choice and is applied as chosen (music included), except that 精确 cannot be used on a live stream.
public enum AudioLoudnessChoice: String, Codable, CaseIterable, Sendable {
    case automatic, off, light, strong, precise

    public var title: String {
        switch self {
        case .automatic: return FL("自动")
        case .off: return FL("关闭")
        case .light: return AudioEffectStrength.light.title
        case .strong: return AudioEffectStrength.strong.title
        case .precise: return FL("精确")
        }
    }
}

/// The dimensions of the custom mode (audio-ui-design 1.4). The custom loudness never uses `automatic`:
/// the custom row offers 关 / 轻 / 强 / 精确, and a stored `automatic` is read as off.
public struct AudioCustomEffects: Codable, Equatable, Sendable {
    public var taste: AudioTasteEQ = .off
    public var night: AudioEffectLevel = .off
    public var voice: AudioEffectLevel = .off
    public var loudness: AudioLoudnessChoice = .off
    /// 耳机环绕.
    public var surround = true
    /// 按设备校正: the class curve of the output device.
    public var deviceCorrection = true

    public init() {}

    public init(from decoder: Decoder) throws {
        let defaults = AudioCustomEffects()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        taste = v(.taste, defaults.taste); night = v(.night, defaults.night); voice = v(.voice, defaults.voice)
        loudness = v(.loudness, defaults.loudness); surround = v(.surround, defaults.surround)
        deviceCorrection = v(.deviceCorrection, defaults.deviceCorrection)
    }
}

/// Everything the user chooses about the audio effects, global (not per file).
public struct AudioEffectSettings: Codable, Equatable, Sendable {
    public var mode: AudioEffectMode = .smart
    /// The strength inside 夜间; changing it does not switch to custom.
    public var nightStrength: AudioEffectStrength = .medium
    /// The strength inside 人声.
    public var voiceStrength: AudioEffectStrength = .medium
    public var custom = AudioCustomEffects()
    /// The loudness choice of settings 音量标准化 (自动 / 关闭 / 轻 / 强 / 精确), used by smart, night and voice.
    public var loudness: AudioLoudnessChoice = .automatic
    /// 多声道片源在耳机上用环绕声 (default on): used by smart, night and voice; custom has its own toggle.
    public var surround = true
    /// 允许系统空间音频 (the AVPlayer line only; the libmpv system-spatial mode is not part of 0.3.0).
    public var allowSystemSpatial = false
    /// True once the legacy 音量标准化 toggle has been looked at (`migrateLegacyNormalize`).
    public var loudnessMigrated = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let defaults = AudioEffectSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        mode = v(.mode, defaults.mode); nightStrength = v(.nightStrength, defaults.nightStrength)
        voiceStrength = v(.voiceStrength, defaults.voiceStrength); custom = v(.custom, defaults.custom)
        loudness = v(.loudness, defaults.loudness); surround = v(.surround, defaults.surround)
        allowSystemSpatial = v(.allowSystemSpatial, defaults.allowSystemSpatial)
        loudnessMigrated = v(.loudnessMigrated, defaults.loudnessMigrated)
    }

    // MARK: Legacy 音量标准化

    /// What the one-time migration of the legacy toggle decided.
    public struct LegacyNormalizeMigration: Equatable, Sendable {
        public var settings: AudioEffectSettings
        /// The caller writes `FlayerAudioSettings.normalize = false` when this is true, so the legacy
        /// base-chain normaliser never runs together with this feature's one.
        public var clearLegacyNormalize: Bool
    }

    /// The one-time migration of the legacy 音量标准化 toggle (audio-spec section 2): a stored
    /// `normalize == true` becomes the loudness choice 轻 and the legacy flag is cleared; a stored `false`
    /// leaves 自动. It runs once (`loudnessMigrated`); a later run changes nothing, so a user who set the
    /// choice again afterwards, or turned the legacy toggle back on by hand, is not overwritten twice.
    /// A loudness choice that is already explicit is never replaced (the flag is still cleared, since the
    /// explicit choice owns loudness now). Pure: the controller stage wires it.
    public static func migrateLegacyNormalize(legacyNormalize: Bool, settings: AudioEffectSettings) -> LegacyNormalizeMigration {
        guard !settings.loudnessMigrated else { return LegacyNormalizeMigration(settings: settings, clearLegacyNormalize: false) }
        var migrated = settings
        migrated.loudnessMigrated = true
        if legacyNormalize, migrated.loudness == .automatic { migrated.loudness = .light }
        return LegacyNormalizeMigration(settings: migrated, clearLegacyNormalize: legacyNormalize)
    }
}
