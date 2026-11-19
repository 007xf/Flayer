import Foundation

/// The audio-delay ledger on the coordinator: mpv's `audio-delay` holds the user's own delay plus the remembered delay of
/// the output device minus what the active filters hold back (`AudioDelayLedger`). The user's part is what the existing
/// delay control shows, stores and steps; the other terms are set by `AudioEffectController` and written with it.
extension PlaybackCoordinator {
    private func ledger(user: Double) -> AudioDelayLedger {
        AudioDelayLedger(userDelay: user, deviceOffset: audioDelayTerms.deviceOffset, filterLatency: audioDelayTerms.filterLatency)
    }

    /// The value for mpv's `audio-delay` when the user's part is `user`.
    func audioDelayWritten(user: Double) -> Double { ledger(user: user).audioDelay }

    /// The user's part when mpv reports `mpvValue`.
    func userAudioDelay(fromMPV mpvValue: Double) -> Double { ledger(user: 0).userDelay(fromMPV: mpvValue) }

    /// Stores the device and filter terms and, with media open on mpv, writes the total. The AVPlayer engine refuses
    /// `audio-delay`; there the terms are only kept.
    func setAudioDelayTerms(_ terms: AudioDelayTerms) async {
        audioDelayTerms = terms
        guard model.engine == .mpv, let core = mpv, model.media != nil else { return }
        try? await core.setProperty("audio-delay", double: audioDelayWritten(user: userAudioDelay))
    }
}
