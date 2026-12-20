import Foundation

/// An immutable, half-open ad-break interval `[start, end)` on the original source timeline (in seconds).
public struct VodAdBreakRange: Equatable, Hashable, Sendable, Comparable {
    public let start: Double
    public let end: Double

    /// Duration of this ad-break interval in seconds (`end - start`).
    public var duration: Double { end - start }

    /// Creates a valid ad-break interval, returning `nil` if either bound is non-finite,
    /// `start < 0`, or `end <= start`.
    public init?(start: Double, end: Double) {
        guard start.isFinite, end.isFinite, start >= 0, end > start else { return nil }
        self.start = start == 0 ? 0 : start
        self.end = end
    }

    /// Returns `true` iff `sourceTime` is finite and falls within `[start, end)`.
    public func contains(sourceTime: Double) -> Bool {
        sourceTime.isFinite && sourceTime >= start && sourceTime < end
    }

    public static func < (lhs: VodAdBreakRange, rhs: VodAdBreakRange) -> Bool {
        lhs.start != rhs.start ? lhs.start < rhs.start : lhs.end < rhs.end
    }
}

/// An immutable kept programme segment `[sourceStart, sourceStart + duration)` on the original
/// source timeline (in seconds).
public struct VodProgrammeSpan: Equatable, Hashable, Sendable, Comparable {
    public let sourceStart: Double
    public let duration: Double

    /// End timestamp of this programme segment on the original source timeline (`sourceStart + duration`).
    public var sourceEnd: Double { sourceStart + duration }

    /// Creates a valid programme span, returning `nil` if bounds are non-finite, `sourceStart < 0`,
    /// `duration <= 0`, or `sourceStart + duration` overflows to infinity.
    public init?(sourceStart: Double, duration: Double) {
        guard sourceStart.isFinite, duration.isFinite, sourceStart >= 0, duration > 0 else { return nil }
        let end = sourceStart + duration
        guard end.isFinite else { return nil }
        self.sourceStart = sourceStart == 0 ? 0 : sourceStart
        self.duration = duration
    }

    public static func < (lhs: VodProgrammeSpan, rhs: VodProgrammeSpan) -> Bool {
        lhs.sourceStart != rhs.sourceStart ? lhs.sourceStart < rhs.sourceStart : lhs.duration < rhs.duration
    }
}

/// Pure bidirectional mapping between original source time and ad-removed programme time.
///
/// Overlapping and touching ad-break intervals are sorted and coalesced on construction into
/// strictly disjoint intervals (`adBreaks[i].end < adBreaks[i + 1].start`).
///
/// Invariants:
/// - Non-finite (`NaN`, `±infinity`) and negative inputs clamp cleanly to `0`.
/// - Both `programmeTime(forSourceTime:)` and `sourceTime(forProgrammeTime:)` are monotonically
///   non-decreasing across all finite inputs and always return finite non-negative values.
/// - `sourceTime(forProgrammeTime:)` never lands inside an ad break; points inside a removed break
///   map to the programme instant immediately following that break, and mapping that instant back
///   snaps to `break.end`.
public struct VodClockRules: Equatable, Hashable, Sendable {
    private struct ProgrammeSegment: Equatable, Hashable, Sendable {
        let sourceStart: Double
        let sourceEnd: Double
        let programmeStart: Double
        let programmeEnd: Double
    }

    /// Canonical sorted, strictly disjoint ad-break intervals.
    public let adBreaks: [VodAdBreakRange]

    private let segments: [ProgrammeSegment]
    private let tailSourceStart: Double
    private let tailProgrammeStart: Double

    /// Total duration of all coalesced ad breaks in seconds (clamped to finite).
    public var totalAdDuration: Double {
        let diff = tailSourceStart - tailProgrammeStart
        return diff > 0 ? diff : 0
    }

    /// Creates clock rules from arbitrary (possibly unsorted, overlapping, or touching) ad breaks.
    public init(adBreaks rawBreaks: [VodAdBreakRange] = []) {
        let normalized = Self.coalesce(rawBreaks)
        self.adBreaks = normalized

        var builtSegments: [ProgrammeSegment] = []
        builtSegments.reserveCapacity(normalized.count)
        var cursorSource = 0.0
        var cursorProgramme = 0.0

        for interval in normalized {
            if interval.start > cursorSource {
                let delta = interval.start - cursorSource
                let rawNext = cursorProgramme + delta
                let nextProgramme = rawNext.isFinite ? min(interval.start, rawNext) : interval.start
                builtSegments.append(
                    ProgrammeSegment(
                        sourceStart: cursorSource,
                        sourceEnd: interval.start,
                        programmeStart: cursorProgramme,
                        programmeEnd: max(cursorProgramme, nextProgramme)
                    )
                )
                cursorProgramme = max(cursorProgramme, nextProgramme)
            }
            cursorSource = interval.end
        }

        self.segments = builtSegments
        self.tailSourceStart = cursorSource
        self.tailProgrammeStart = cursorProgramme
    }

    /// Creates clock rules from the kept programme spans of an edited stream and an optional total
    /// `sourceDuration`, deriving the complementary pre-roll, mid-roll, and post-roll ad breaks while
    /// preserving each non-overlapping span's exact `duration` for binary64 cut-point fidelity.
    public init(keptSpans: [VodProgrammeSpan], sourceDuration: Double? = nil) {
        let sorted = keptSpans.sorted()
        var breaks: [VodAdBreakRange] = []
        breaks.reserveCapacity(sorted.count + 1)
        var builtSegments: [ProgrammeSegment] = []
        builtSegments.reserveCapacity(sorted.count)

        var cursorSource = 0.0
        var cursorProgramme = 0.0

        for span in sorted {
            if span.sourceStart > cursorSource,
               let gap = VodAdBreakRange(start: cursorSource, end: span.sourceStart)
            {
                breaks.append(gap)
                cursorSource = span.sourceStart
            }

            if span.sourceStart >= cursorSource {
                // Non-overlapping span: preserve exact `span.duration` without `end - start` drift.
                let nextProgramme = cursorProgramme + span.duration
                let boundedNextProgramme = nextProgramme.isFinite ? nextProgramme : Double.greatestFiniteMagnitude
                builtSegments.append(
                    ProgrammeSegment(
                        sourceStart: span.sourceStart,
                        sourceEnd: span.sourceEnd,
                        programmeStart: cursorProgramme,
                        programmeEnd: max(cursorProgramme, boundedNextProgramme)
                    )
                )
                cursorProgramme = max(cursorProgramme, boundedNextProgramme)
                cursorSource = span.sourceEnd
            } else if span.sourceEnd > cursorSource {
                // Overlapping synthetic span: extend only by the uncovered tail.
                let delta = span.sourceEnd - cursorSource
                let nextProgramme = cursorProgramme + delta
                let boundedNextProgramme = nextProgramme.isFinite ? nextProgramme : Double.greatestFiniteMagnitude
                builtSegments.append(
                    ProgrammeSegment(
                        sourceStart: cursorSource,
                        sourceEnd: span.sourceEnd,
                        programmeStart: cursorProgramme,
                        programmeEnd: max(cursorProgramme, boundedNextProgramme)
                    )
                )
                cursorProgramme = max(cursorProgramme, boundedNextProgramme)
                cursorSource = span.sourceEnd
            }
        }

        if let sourceDuration,
           sourceDuration.isFinite,
           sourceDuration > cursorSource,
           let tailGap = VodAdBreakRange(start: cursorSource, end: sourceDuration)
        {
            breaks.append(tailGap)
            cursorSource = sourceDuration
        }

        self.adBreaks = Self.coalesce(breaks)
        self.segments = builtSegments
        self.tailSourceStart = cursorSource
        self.tailProgrammeStart = cursorProgramme
    }

    /// Returns the coalesced ad break containing `sourceTime`, or `nil` if `sourceTime` is in programme time
    /// or non-finite.
    public func adBreak(containingSourceTime sourceTime: Double) -> VodAdBreakRange? {
        guard sourceTime.isFinite, sourceTime >= 0, !adBreaks.isEmpty else { return nil }
        var low = 0
        var high = adBreaks.count
        while low < high {
            let mid = low + (high - low) / 2
            if adBreaks[mid].end <= sourceTime {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low < adBreaks.count else { return nil }
        let candidate = adBreaks[low]
        return candidate.contains(sourceTime: sourceTime) ? candidate : nil
    }

    /// Returns `true` iff `sourceTime` is finite and falls within `[start, end)` of any ad break.
    public func isInAdBreak(sourceTime: Double) -> Bool {
        adBreak(containingSourceTime: sourceTime) != nil
    }

    /// Maps an original source timestamp (seconds) to the edited programme timeline.
    ///
    /// Non-finite and negative inputs return `0`. Timestamps inside an ad break `[start, end)` map
    /// to the constant programme timestamp at `start` (equivalently `end`).
    public func programmeTime(forSourceTime sourceTime: Double) -> Double {
        guard sourceTime.isFinite, sourceTime > 0 else { return 0 }
        if sourceTime >= tailSourceStart {
            let delta = sourceTime - tailSourceStart
            let raw = tailProgrammeStart + delta
            let clamped: Double
            if raw.isFinite {
                clamped = tailProgrammeStart <= tailSourceStart ? min(sourceTime, raw) : raw
            } else {
                clamped = Double.greatestFiniteMagnitude
            }
            return clamped == 0 ? 0 : clamped
        }

        // First segment with sourceEnd > sourceTime.
        var low = 0
        var high = segments.count
        while low < high {
            let mid = low + (high - low) / 2
            if segments[mid].sourceEnd <= sourceTime {
                low = mid + 1
            } else {
                high = mid
            }
        }

        guard low < segments.count else {
            return tailProgrammeStart == 0 ? 0 : tailProgrammeStart
        }

        let segment = segments[low]
        if sourceTime <= segment.sourceStart {
            return segment.programmeStart == 0 ? 0 : segment.programmeStart
        }
        let delta = sourceTime - segment.sourceStart
        let raw = segment.programmeStart + delta
        let clamped = raw.isFinite ? min(segment.programmeEnd, raw) : segment.programmeEnd
        return clamped == 0 ? 0 : clamped
    }

    /// Maps an edited programme timestamp (seconds) back to the original source timeline.
    ///
    /// Non-finite and negative inputs are clamped to programme time `0` (which maps to the end of
    /// any pre-roll ad break starting at `0`, or `0` when there is no pre-roll).
    public func sourceTime(forProgrammeTime programmeTime: Double) -> Double {
        let clamped = (programmeTime.isFinite && programmeTime > 0) ? programmeTime : 0
        if clamped >= tailProgrammeStart {
            let delta = clamped - tailProgrammeStart
            let raw = tailSourceStart + delta
            let bounded = raw.isFinite ? raw : Double.greatestFiniteMagnitude
            return bounded == 0 ? 0 : bounded
        }

        // First segment with programmeEnd > clamped (automatically skips zero-programme-width segments).
        var low = 0
        var high = segments.count
        while low < high {
            let mid = low + (high - low) / 2
            if segments[mid].programmeEnd <= clamped {
                low = mid + 1
            } else {
                high = mid
            }
        }

        guard low < segments.count else {
            let delta = max(0, clamped - tailProgrammeStart)
            let raw = tailSourceStart + delta
            let bounded = raw.isFinite ? raw : Double.greatestFiniteMagnitude
            return bounded == 0 ? 0 : bounded
        }

        let segment = segments[low]
        let delta = max(0, clamped - segment.programmeStart)
        let raw = segment.sourceStart + delta
        let bounded = raw.isFinite ? min(segment.sourceEnd, raw) : segment.sourceEnd
        return bounded == 0 ? 0 : bounded
    }

    /// Computes the remaining programme duration when all ad breaks overlapping `[0, sourceDuration)`
    /// are excluded. Non-finite and negative durations return `0`.
    public func programmeDuration(sourceDuration: Double) -> Double {
        programmeTime(forSourceTime: sourceDuration)
    }

    /// Maps an original source timestamp to the edited programme timeline, clamped to the finite
    /// media span `[0, sourceDuration]`. Non-finite or non-positive durations return `0`.
    public func boundedProgrammeTime(forSourceTime sourceTime: Double, sourceDuration: Double) -> Double {
        guard sourceDuration.isFinite, sourceDuration > 0 else { return 0 }
        guard sourceTime.isFinite, sourceTime > 0 else { return 0 }
        return programmeTime(forSourceTime: min(sourceTime, sourceDuration))
    }

    /// Maps an edited programme timestamp back to the original source timeline, clamped to the finite
    /// media span `[0, sourceDuration]`. Programme timestamps at or past `programmeDuration(sourceDuration:)`
    /// return `sourceDuration`.
    public func boundedSourceTime(forProgrammeTime programmeTime: Double, sourceDuration: Double) -> Double {
        guard sourceDuration.isFinite, sourceDuration > 0 else { return 0 }
        let totalProgramme = programmeDuration(sourceDuration: sourceDuration)
        let clamped = (programmeTime.isFinite && programmeTime > 0) ? programmeTime : 0
        if clamped >= totalProgramme {
            return sourceDuration
        }
        let mapped = sourceTime(forProgrammeTime: clamped)
        let bounded = min(sourceDuration, mapped)
        return bounded == 0 ? 0 : bounded
    }

    /// Computes cumulative ad seconds excluded within `[0, sourceTime)`.
    /// Non-finite and negative timestamps return `0`.
    public func removedDuration(upToSourceTime sourceTime: Double) -> Double {
        guard sourceTime.isFinite, sourceTime > 0 else { return 0 }
        let removed = sourceTime - programmeTime(forSourceTime: sourceTime)
        return removed > 0 ? removed : 0
    }

    private static func coalesce(_ rawBreaks: [VodAdBreakRange]) -> [VodAdBreakRange] {
        guard !rawBreaks.isEmpty else { return [] }
        let sorted = rawBreaks.sorted()
        var merged: [VodAdBreakRange] = []
        merged.reserveCapacity(sorted.count)
        for interval in sorted {
            if let last = merged.last, interval.start <= last.end {
                if interval.end > last.end, let combined = VodAdBreakRange(start: last.start, end: interval.end) {
                    merged[merged.count - 1] = combined
                }
            } else {
                merged.append(interval)
            }
        }
        return merged
    }
}
