import Foundation

/// Immutable monotonic token identifying a single playback open/close lifecycle generation.
public struct PlaybackGenerationToken: Equatable, Hashable, Sendable, Comparable {
    public let rawValue: UInt64

    /// Generation zero before any item has been opened.
    public static let initial = PlaybackGenerationToken(rawValue: 0)

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    /// Advances the generation counter using wrapping addition so `UInt64.max` never traps.
    public func next() -> PlaybackGenerationToken {
        PlaybackGenerationToken(rawValue: rawValue &+ 1)
    }

    /// Returns `true` iff `self` matches the active generation token.
    public func isCurrent(relativeTo active: PlaybackGenerationToken) -> Bool {
        self == active
    }

    /// Returns `true` iff `self` no longer matches the active generation token.
    public func isStale(relativeTo active: PlaybackGenerationToken) -> Bool {
        self != active
    }

    /// Returns `true` iff `self` is absent from `allowed` (useful during pre-open/opening handoffs).
    public func isStale(relativeToAllowed allowed: Set<PlaybackGenerationToken>) -> Bool {
        !allowed.contains(self)
    }

    public static func < (lhs: PlaybackGenerationToken, rhs: PlaybackGenerationToken) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Origin of the resolved start timestamp in a `PlaybackOpenPlan`.
public enum PlaybackStartReason: String, Equatable, Hashable, Sendable {
    case beginning
    case resumed
    case explicit
    case live
}

/// Immutable value plan capturing resolved start time and generation identity for a playback open.
public struct PlaybackOpenPlan: Equatable, Hashable, Sendable {
    /// Saved positions at or below this threshold (5 seconds) start from the beginning.
    public static let defaultResumeThreshold: Double = 5.0

    /// Saved positions with less than this remaining time before duration (5 seconds) start from the beginning.
    public static let defaultFinishMargin: Double = 5.0

    public let generation: PlaybackGenerationToken
    public let effectiveStartTime: Double
    public let startReason: PlaybackStartReason
    public let autoplay: Bool

    public init(
        generation: PlaybackGenerationToken,
        effectiveStartTime: Double,
        startReason: PlaybackStartReason,
        autoplay: Bool
    ) {
        self.generation = generation
        if effectiveStartTime.isFinite, effectiveStartTime > 0 {
            self.effectiveStartTime = effectiveStartTime
        } else {
            self.effectiveStartTime = 0
        }
        self.startReason = startReason
        self.autoplay = autoplay
    }

    /// Returns `true` iff this open plan's generation matches `activeGeneration`.
    public func isCurrent(relativeTo activeGeneration: PlaybackGenerationToken) -> Bool {
        generation.isCurrent(relativeTo: activeGeneration)
    }

    /// Returns `true` iff this open plan's generation is stale relative to `activeGeneration`.
    public func isStale(relativeTo activeGeneration: PlaybackGenerationToken) -> Bool {
        generation.isStale(relativeTo: activeGeneration)
    }

    /// Determines whether a saved playback `position` should be resumed for a media item of `duration`.
    ///
    /// Rules:
    /// - `position` must be finite and strictly greater than `resumeThreshold` (default `> 5s`).
    /// - When `duration` is known (finite and `> 0`), `position` must be strictly less than `duration`
    ///   and remaining time `duration - position` must not be within `finishMargin` (default `< 5s`).
    /// - When `duration` is `nil`, `<= 0`, or non-finite, duration is treated as unknown and does not
    ///   exclude a valid `position > resumeThreshold`.
    public static func isResumable(
        position: Double,
        duration: Double? = nil,
        resumeThreshold: Double = defaultResumeThreshold,
        finishMargin: Double = defaultFinishMargin
    ) -> Bool {
        let threshold = sanitizeNonNegative(resumeThreshold, fallback: defaultResumeThreshold)
        let margin = sanitizeNonNegative(finishMargin, fallback: defaultFinishMargin)
        guard position.isFinite, position > threshold else { return false }
        if let duration, duration.isFinite, duration > 0 {
            guard position < duration else { return false }
            return (duration - position) >= margin
        }
        return true
    }

    /// Resolves an immutable `PlaybackOpenPlan` from caller request, saved position, duration, and flags.
    ///
    /// Precedence:
    /// 1. Live streams always resolve to `0` with reason `.live`.
    /// 2. An explicit start time always overrides any saved resume position (clamped to `[0, duration]`
    ///    when duration is known; non-finite or negative values clamp to `0`).
    /// 3. When `explicitStartTime == nil`, `resumeEnabled && persistHistory`, and `savedResumePosition`
    ///    satisfies `isResumable(...)`, playback resumes at `savedResumePosition` (`.resumed`).
    /// 4. Otherwise playback starts from `0` (`.beginning`).
    public static func resolve(
        generation: PlaybackGenerationToken,
        explicitStartTime: Double? = nil,
        savedResumePosition: Double? = nil,
        duration: Double? = nil,
        resumeEnabled: Bool = true,
        persistHistory: Bool = true,
        isLive: Bool = false,
        autoplay: Bool = true,
        resumeThreshold: Double = defaultResumeThreshold,
        finishMargin: Double = defaultFinishMargin
    ) -> PlaybackOpenPlan {
        if isLive {
            return PlaybackOpenPlan(
                generation: generation,
                effectiveStartTime: 0,
                startReason: .live,
                autoplay: autoplay
            )
        }

        if let explicit = explicitStartTime {
            let clamped = clampExplicitStartTime(explicit, duration: duration)
            return PlaybackOpenPlan(
                generation: generation,
                effectiveStartTime: clamped,
                startReason: .explicit,
                autoplay: autoplay
            )
        }

        if resumeEnabled,
           persistHistory,
           let saved = savedResumePosition,
           isResumable(
               position: saved,
               duration: duration,
               resumeThreshold: resumeThreshold,
               finishMargin: finishMargin
           )
        {
            return PlaybackOpenPlan(
                generation: generation,
                effectiveStartTime: saved,
                startReason: .resumed,
                autoplay: autoplay
            )
        }

        return PlaybackOpenPlan(
            generation: generation,
            effectiveStartTime: 0,
            startReason: .beginning,
            autoplay: autoplay
        )
    }

    /// Returns `true` when `position` is finite and falls within `finishMargin` (`< 5s` by default)
    /// of a known positive `duration` (or at/past `duration`).
    public static func isWithinFinishMargin(
        position: Double,
        duration: Double?,
        finishMargin: Double = defaultFinishMargin
    ) -> Bool {
        guard position.isFinite, let duration, duration.isFinite, duration > 0 else { return false }
        let margin = sanitizeNonNegative(finishMargin, fallback: defaultFinishMargin)
        return position >= duration || (duration - position) < margin
    }

    /// Returns `true` when this plan resumed an unknown-duration item and the newly discovered
    /// `knownDuration` places `effectiveStartTime` within `finishMargin` (`< 5s` by default) of the end.
    public func shouldResetToBeginning(
        knownDuration: Double,
        finishMargin: Double = defaultFinishMargin
    ) -> Bool {
        guard startReason == .resumed else { return false }
        return Self.isWithinFinishMargin(
            position: effectiveStartTime,
            duration: knownDuration,
            finishMargin: finishMargin
        )
    }

    /// Returns an updated immutable plan after duration becomes known; resets resumed positions that
    /// fall inside `finishMargin` to `0` (`.beginning`), while leaving explicit and live plans untouched.
    public func refined(
        forKnownDuration knownDuration: Double,
        finishMargin: Double = defaultFinishMargin
    ) -> PlaybackOpenPlan {
        guard shouldResetToBeginning(knownDuration: knownDuration, finishMargin: finishMargin) else {
            return self
        }
        return PlaybackOpenPlan(
            generation: generation,
            effectiveStartTime: 0,
            startReason: .beginning,
            autoplay: autoplay
        )
    }

    private static func clampExplicitStartTime(_ raw: Double, duration: Double?) -> Double {
        guard raw.isFinite, raw > 0 else { return 0 }
        if let duration, duration.isFinite, duration > 0 {
            let clamped = min(raw, duration)
            return clamped == 0 ? 0 : clamped
        }
        return raw
    }

    private static func sanitizeNonNegative(_ value: Double, fallback: Double) -> Double {
        guard value.isFinite, value >= 0 else { return fallback }
        return value == 0 ? 0 : value
    }
}
