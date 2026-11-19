import AVFoundation

/// The switch 允许系统空间音频 on the AVFoundation line (audio-spec 12.2; audio-05 section 3). macOS decides whether an
/// `AVPlayerItem` gets system spatial audio (AirPods, Spatialize Stereo); the application cannot enable it, query it or see
/// whether it is happening. What it can do is say which source layouts the system may spatialise, through
/// `allowedAudioSpatializationFormats` of the item. This type is that mapping and nothing else: there is no claim anywhere that
/// the system is spatialising.
///
/// - On: `monoStereoAndMultichannel`, so stereo as well as 5.1/7.1 may be spatialised, set explicitly on every item the
///   application creates (documents the intent, immune to a change of the platform default).
/// - Off (the default): the application sets nothing, so every item keeps the platform's own default. Setting `none` here would
///   switch off a behaviour that is on today, which the switch's default must not do.
/// - Turned off again while an item that was set to "on" is loaded: that item is put back to the platform's documented default
///   (`monoStereoAndMultichannel` with video, `multichannel` for audio only; AVPlayerItem.h of the macOS SDK).
///
/// The application's own surround (`@sur`) is withheld while the switch is on (`AudioEffectInputs.systemSpatialActive`).
public enum SystemSpatialAudio {
    /// The value to set on a new item; nil: leave the item alone.
    public static func formatsForNewItem(allowed: Bool) -> AVAudioSpatializationFormats? {
        allowed ? .monoStereoAndMultichannel : nil
    }

    /// The value for an item that already exists when the switch changes: the explicit "on" value, or the documented platform
    /// default for that kind of item.
    public static func formatsForExistingItem(allowed: Bool, hasVideo: Bool) -> AVAudioSpatializationFormats {
        if allowed { return .monoStereoAndMultichannel }
        return hasVideo ? .monoStereoAndMultichannel : .multichannel
    }

    /// For an item the application has just created.
    @MainActor public static func configure(_ item: AVPlayerItem, allowed: Bool) {
        if let formats = formatsForNewItem(allowed: allowed) { item.allowedAudioSpatializationFormats = formats }
    }

    /// For the item that is loaded when the switch changes.
    @MainActor public static func update(_ item: AVPlayerItem, allowed: Bool, hasVideo: Bool) {
        item.allowedAudioSpatializationFormats = formatsForExistingItem(allowed: allowed, hasVideo: hasVideo)
    }
}
