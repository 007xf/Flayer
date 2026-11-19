import Foundation

/// The parts of the sound's timing against the picture, and the one number written to mpv's `audio-delay`.
///
/// Sign convention (mpv `audio-delay`, man page: positive values delay the audio): the user's delay and the
/// device delay are both in that sign, so +0.10 means "play the sound 0.10 s later", the way the existing
/// 音频延迟 stepper and `PlaybackCoordinator.setAudioDelay` already write it.
/// Filters are the opposite case: they only ever make the sound later. A filter that holds the audio back by
/// `filterLatency` seconds has to be compensated by writing that much less, so it enters the total with a minus.
///
///     audioDelay = userDelay + deviceOffset - filterLatency
///
/// mpv already adds the output latency the device reports; nothing of that is in this sum (adding it would
/// correct twice). `deviceOffset` is only what the user remembered for the device.
///
/// The inspector shows `userDelay` and `deviceOffset` apart; mpv's property holds the sum, so `userDelay(fromMPV:)`
/// gives the user's part back when mpv reports a changed value (the user's stepper moved it).
public struct AudioDelayLedger: Equatable, Sendable {
    /// The user's delay for this file, seconds (same sign as `audio-delay`).
    public var userDelay: Double
    /// The remembered delay of the current output device, seconds (same sign).
    public var deviceOffset: Double
    /// Seconds by which the active filters delay the sound; 0 for the default recipes. Never negative.
    public var filterLatency: Double

    public init(userDelay: Double = 0, deviceOffset: Double = 0, filterLatency: Double = 0) {
        self.userDelay = Self.finite(userDelay)
        self.deviceOffset = Self.finite(deviceOffset)
        self.filterLatency = max(0, Self.finite(filterLatency))
    }

    /// The value for mpv's `audio-delay`.
    public var audioDelay: Double { Self.round(userDelay + deviceOffset - filterLatency) }

    /// What the user's part is when mpv's `audio-delay` reads `mpvValue` while the device and filter parts are as in this ledger.
    public func userDelay(fromMPV mpvValue: Double) -> Double {
        Self.round(Self.finite(mpvValue) - deviceOffset + filterLatency)
    }

    /// The part of the delay that a person sees as a single sync number (user plus device, without the filters' own compensation).
    public var perceivedDelay: Double { Self.round(userDelay + deviceOffset) }

    /// The value to write when a file opens, local or live alike. `userDelayPlan` is what the per-file sync policy
    /// returns for a new file (`FlayerMediaCommandService.delaysForNewFile().audio`: 0 for the default per-file policy,
    /// the saved value for the others, nil when it gives none). The old guard that skipped the plan for a live open
    /// is not part of this: a live open gets the same sum, so the device part is applied to live streams as well.
    public static func valueForOpen(userDelayPlan: Double?, deviceOffset: Double, filterLatency: Double = 0) -> Double {
        AudioDelayLedger(userDelay: userDelayPlan ?? 0, deviceOffset: deviceOffset, filterLatency: filterLatency).audioDelay
    }

    private static func finite(_ value: Double) -> Double { value.isFinite ? value : 0 }
    /// Removes floating-point noise from sums of hundredths (one microsecond is far below anything audible).
    private static func round(_ value: Double) -> Double { (value * 1_000_000).rounded() / 1_000_000 }
}
