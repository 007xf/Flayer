import Foundation
import Testing
import FlayerDomainRules

@Suite("VodClockRules pure domain tests")
struct VodClockRulesTests {
    // Independent naive O(n) reference oracle for differential testing.
    private struct NaiveClockOracle {
        let breaks: [VodAdBreakRange]

        func programmeTime(forSourceTime source: Double) -> Double {
            guard source.isFinite, source > 0 else { return 0 }
            var removed = 0.0
            for interval in breaks {
                if source <= interval.start { break }
                if source < interval.end {
                    removed += source - interval.start
                    break
                }
                removed += interval.end - interval.start
            }
            return max(0, source - removed)
        }

        func sourceTime(forProgrammeTime programme: Double) -> Double {
            let clamped = (programme.isFinite && programme > 0) ? programme : 0
            var cursor = clamped
            for interval in breaks {
                if cursor < interval.start { break }
                cursor += interval.end - interval.start
            }
            return cursor.isFinite ? cursor : Double.greatestFiniteMagnitude
        }
    }

    @Test func rangeRejectsInvalidBoundsAndNormalizesNegativeZero() {
        #expect(VodAdBreakRange(start: .nan, end: 10) == nil)
        #expect(VodAdBreakRange(start: 0, end: .nan) == nil)
        #expect(VodAdBreakRange(start: .infinity, end: .infinity) == nil)
        #expect(VodAdBreakRange(start: 0, end: .infinity) == nil)
        #expect(VodAdBreakRange(start: -.infinity, end: 5) == nil)
        #expect(VodAdBreakRange(start: -1, end: 5) == nil)
        #expect(VodAdBreakRange(start: 5, end: 5) == nil)
        #expect(VodAdBreakRange(start: 10, end: 5) == nil)

        let zeroStart = VodAdBreakRange(start: -0.0, end: 12.5)
        #expect(zeroStart != nil)
        #expect(zeroStart?.start == 0)
        #expect(zeroStart?.start.sign == .plus)
        #expect(zeroStart?.duration == 12.5)
        #expect(zeroStart?.contains(sourceTime: 0) == true)
        #expect(zeroStart?.contains(sourceTime: 12.5) == false)
        #expect(zeroStart?.contains(sourceTime: .nan) == false)
    }

    @Test func emptyBreaksActAsClampedIdentity() {
        let rules = VodClockRules()
        #expect(rules.adBreaks.isEmpty)
        #expect(rules.totalAdDuration == 0)

        for value in [0.0, 1.5, 42.0, 3_600.25] {
            #expect(rules.programmeTime(forSourceTime: value) == value)
            #expect(rules.sourceTime(forProgrammeTime: value) == value)
            #expect(rules.programmeDuration(sourceDuration: value) == value)
            #expect(rules.removedDuration(upToSourceTime: value) == 0)
            #expect(!rules.isInAdBreak(sourceTime: value))
        }

        for invalid in [-10.0, -0.0, .nan, .signalingNaN, .infinity, -.infinity] {
            let p = rules.programmeTime(forSourceTime: invalid)
            let s = rules.sourceTime(forProgrammeTime: invalid)
            let d = rules.programmeDuration(sourceDuration: invalid)
            #expect(p == 0 && p.sign == .plus)
            #expect(s == 0 && s.sign == .plus)
            #expect(d == 0 && d.sign == .plus)
        }
    }

    @Test func preRollMidRollAndTouchingBreaksCoalesceAndMapAccurately() throws {
        let breaks = try [
            #require(VodAdBreakRange(start: 30, end: 40)),
            #require(VodAdBreakRange(start: 0, end: 10)),
            #require(VodAdBreakRange(start: 35, end: 50)),  // overlaps [30, 40)
            #require(VodAdBreakRange(start: 50, end: 60)),  // touches [30, 50)
            #require(VodAdBreakRange(start: 10, end: 15)),  // touches pre-roll [0, 10)
        ]
        let rules = VodClockRules(adBreaks: breaks)
        #expect(rules.adBreaks == [
            try #require(VodAdBreakRange(start: 0, end: 15)),
            try #require(VodAdBreakRange(start: 30, end: 60)),
        ])
        #expect(rules.totalAdDuration == 45)

        // Pre-roll [0, 15): programme 0 starts at source 15.
        #expect(rules.programmeTime(forSourceTime: 0) == 0)
        #expect(rules.programmeTime(forSourceTime: 7.5) == 0)
        #expect(rules.programmeTime(forSourceTime: 15) == 0)
        #expect(rules.sourceTime(forProgrammeTime: 0) == 15)
        #expect(rules.sourceTime(forProgrammeTime: -5) == 15)
        #expect(rules.sourceTime(forProgrammeTime: .nan) == 15)

        // Programme segment [15, 30) -> programme [0, 15).
        #expect(rules.programmeTime(forSourceTime: 22.5) == 7.5)
        #expect(rules.sourceTime(forProgrammeTime: 7.5) == 22.5)

        // Mid-roll [30, 60) collapses to programme 15; sourceTime(15) jumps to 60.
        #expect(rules.programmeTime(forSourceTime: 30) == 15)
        #expect(rules.programmeTime(forSourceTime: 44.2) == 15)
        #expect(rules.programmeTime(forSourceTime: 60) == 15)
        #expect(rules.sourceTime(forProgrammeTime: 15) == 60)

        // Tail [60, inf) -> programme [15, inf).
        #expect(rules.programmeTime(forSourceTime: 90) == 45)
        #expect(rules.sourceTime(forProgrammeTime: 45) == 90)

        // Duration accounting including partial ad-break overlap at the end.
        #expect(rules.programmeDuration(sourceDuration: 10) == 0)
        #expect(rules.programmeDuration(sourceDuration: 25) == 10)
        #expect(rules.programmeDuration(sourceDuration: 45) == 15)
        #expect(rules.programmeDuration(sourceDuration: 100) == 55)
    }

    @Test func seededPropertyMonotonicityRoundTripAndDifferentialOracle() {
        let seed = DomainFuzzSeed.resolve(default: 0x564F_4443_4C4F_434B)
        var rng = SeededLCG(seed: seed)

        for iter in 0..<250 {
            let count = rng.nextInt(in: 0...18)
            var rawBreaks: [VodAdBreakRange] = []
            rawBreaks.reserveCapacity(count)
            for _ in 0..<count {
                let start = Double(rng.nextInt(in: 0...4_000)) / 4.0
                let len = Double(rng.nextInt(in: 1...240)) / 4.0
                if let range = VodAdBreakRange(start: start, end: start + len) {
                    rawBreaks.append(range)
                }
            }

            let rules = VodClockRules(adBreaks: rawBreaks)
            let oracle = NaiveClockOracle(breaks: rules.adBreaks)

            // Property 1: coalesced breaks are strictly disjoint and ordered.
            for (prev, curr) in zip(rules.adBreaks, rules.adBreaks.dropFirst()) {
                #expect(
                    prev.end < curr.start,
                    "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) non-disjoint breaks \(prev) and \(curr)"
                )
            }

            // Property 2: permutation and duplication invariance.
            let duplicated = rawBreaks + rawBreaks.reversed()
            #expect(
                VodClockRules(adBreaks: duplicated) == rules,
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) permutation/duplication mismatch"
            )

            // Property 3: monotonicity, differential agreement, and round-trip invariants.
            var samples: [Double] = [0.0, 0.25, 1_500.0]
            for b in rules.adBreaks {
                samples.append(max(0, b.start - 0.125))
                samples.append(b.start)
                samples.append((b.start + b.end) * 0.5)
                samples.append(b.end)
                samples.append(b.end + 0.125)
            }
            for _ in 0..<20 {
                samples.append(Double(rng.nextInt(in: 0...6_000)) / 4.0)
            }
            samples.sort()

            var prevProg = -1.0
            var prevSrc = -1.0
            for t in samples {
                let prog = rules.programmeTime(forSourceTime: t)
                let oracleProg = oracle.programmeTime(forSourceTime: t)
                #expect(
                    prog.isFinite && prog >= 0 && prog <= t,
                    "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) t=\(t) out-of-bounds prog=\(prog)"
                )
                #expect(
                    prog >= prevProg,
                    "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) non-monotonic programmeTime at t=\(t): \(prog) < \(prevProg)"
                )
                #expect(
                    abs(prog - oracleProg) <= 1e-9,
                    "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) t=\(t) oracle mismatch prog=\(prog) oracle=\(oracleProg)"
                )
                prevProg = prog

                // Source round-trip: exact outside ad breaks, snaps to break.end inside ad breaks.
                let mappedBack = rules.sourceTime(forProgrammeTime: prog)
                if let containing = rules.adBreak(containingSourceTime: t) {
                    #expect(
                        abs(mappedBack - containing.end) <= 1e-9,
                        "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) t=\(t) inside \(containing) mappedBack=\(mappedBack)"
                    )
                } else {
                    #expect(
                        abs(mappedBack - t) <= 1e-9,
                        "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) t=\(t) outside break mappedBack=\(mappedBack)"
                    )
                }

                // Programme -> Source -> Programme round-trip & never lands in an ad break.
                let src = rules.sourceTime(forProgrammeTime: t)
                let oracleSrc = oracle.sourceTime(forProgrammeTime: t)
                #expect(
                    src.isFinite && src >= t,
                    "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) p=\(t) invalid src=\(src)"
                )
                #expect(
                    src >= prevSrc,
                    "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) non-monotonic sourceTime at p=\(t): \(src) < \(prevSrc)"
                )
                #expect(
                    abs(src - oracleSrc) <= 1e-9,
                    "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) p=\(t) oracle src mismatch src=\(src) oracle=\(oracleSrc)"
                )
                #expect(
                    !rules.isInAdBreak(sourceTime: src),
                    "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) p=\(t) landed inside ad break at src=\(src)"
                )
                let rtProg = rules.programmeTime(forSourceTime: src)
                #expect(
                    abs(rtProg - t) <= 1e-9,
                    "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) p=\(t) round-trip prog=\(rtProg)"
                )
                prevSrc = src

                // Duration accounting invariant.
                let dur = rules.programmeDuration(sourceDuration: t)
                let rem = rules.removedDuration(upToSourceTime: t)
                #expect(
                    abs((dur + rem) - t) <= 1e-9,
                    "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) t=\(t) dur=\(dur) rem=\(rem)"
                )
            }
        }
    }

    @Test func fuzzExtremeValuesAndLargeScheduleStayFiniteAndMonotonic() {
        let seed = DomainFuzzSeed.resolve(default: 0x4558_5452_454D_4531)
        var rng = SeededLCG(seed: seed)

        // 4,000 disjoint breaks verify O(log n) lookup speed and zero stack issues.
        let largeBreaks: [VodAdBreakRange] = (0..<4_000).compactMap { (idx: Int) -> VodAdBreakRange? in
            let start = Double(idx * 20 + 5)
            let end = Double(idx * 20 + 10)
            return VodAdBreakRange(start: start, end: end)
        }
        let largeRules = VodClockRules(adBreaks: largeBreaks)
        #expect(largeRules.adBreaks.count == 4_000)
        #expect(largeRules.totalAdDuration == 20_000)
        #expect(largeRules.programmeTime(forSourceTime: 80_000) == 60_000)
        #expect(largeRules.sourceTime(forProgrammeTime: 60_000) == 80_000)

        var finiteSamples: [Double] = []
        for iter in 0..<400 {
            let x = rng.nextInterestingDouble()
            let p = largeRules.programmeTime(forSourceTime: x)
            let s = largeRules.sourceTime(forProgrammeTime: x)
            let d = largeRules.programmeDuration(sourceDuration: x)
            #expect(
                p.isFinite && p >= 0 && s.isFinite && s >= 0 && d.isFinite && d >= 0,
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) x=\(x) produced non-finite/negative p=\(p) s=\(s) d=\(d)"
            )
            #expect(
                !largeRules.isInAdBreak(sourceTime: s),
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) x=\(x) sourceTime=\(s) landed in break"
            )
            if x.isFinite {
                finiteSamples.append(x)
            }
        }

        finiteSamples.sort()
        for (a, b) in zip(finiteSamples, finiteSamples.dropFirst()) {
            #expect(
                largeRules.programmeTime(forSourceTime: a) <= largeRules.programmeTime(forSourceTime: b),
                "seed=\(DomainFuzzSeed.hex(seed)) monotonicity violated for a=\(a) b=\(b)"
            )
            #expect(
                largeRules.sourceTime(forProgrammeTime: a) <= largeRules.sourceTime(forProgrammeTime: b),
                "seed=\(DomainFuzzSeed.hex(seed)) sourceTime monotonicity violated for a=\(a) b=\(b)"
            )
        }
    }

    @Test func keptSpansDerivePreMidPostRollBreaksAndBoundedClamping() throws {
        #expect(VodProgrammeSpan(sourceStart: -1, duration: 5) == nil)
        #expect(VodProgrammeSpan(sourceStart: 0, duration: 0) == nil)
        #expect(VodProgrammeSpan(sourceStart: 0, duration: -5) == nil)
        #expect(VodProgrammeSpan(sourceStart: .nan, duration: 5) == nil)
        #expect(VodProgrammeSpan(sourceStart: Double.greatestFiniteMagnitude, duration: Double.greatestFiniteMagnitude) == nil)

        let spans = try [
            #require(VodProgrammeSpan(sourceStart: 80, duration: 40)),
            #require(VodProgrammeSpan(sourceStart: 10, duration: 50)),
        ]
        let rules = VodClockRules(keptSpans: spans, sourceDuration: 150)
        #expect(rules.adBreaks == [
            try #require(VodAdBreakRange(start: 0, end: 10)),
            try #require(VodAdBreakRange(start: 60, end: 80)),
            try #require(VodAdBreakRange(start: 120, end: 150)),
        ])
        #expect(rules.programmeDuration(sourceDuration: 150) == 90)

        #expect(rules.boundedProgrammeTime(forSourceTime: -5, sourceDuration: 150) == 0)
        #expect(rules.boundedProgrammeTime(forSourceTime: 5, sourceDuration: 150) == 0)
        #expect(rules.boundedProgrammeTime(forSourceTime: 35, sourceDuration: 150) == 25)
        #expect(rules.boundedProgrammeTime(forSourceTime: 70, sourceDuration: 150) == 50)
        #expect(rules.boundedProgrammeTime(forSourceTime: 135, sourceDuration: 150) == 90)
        #expect(rules.boundedProgrammeTime(forSourceTime: 999, sourceDuration: 150) == 90)

        #expect(rules.boundedSourceTime(forProgrammeTime: -5, sourceDuration: 150) == 10)
        #expect(rules.boundedSourceTime(forProgrammeTime: 0, sourceDuration: 150) == 10)
        #expect(rules.boundedSourceTime(forProgrammeTime: 25, sourceDuration: 150) == 35)
        #expect(rules.boundedSourceTime(forProgrammeTime: 50, sourceDuration: 150) == 80)
        #expect(rules.boundedSourceTime(forProgrammeTime: 90, sourceDuration: 150) == 150)
        #expect(rules.boundedSourceTime(forProgrammeTime: 500, sourceDuration: 150) == 150)

        // Non-positive or non-finite sourceDuration returns 0.
        for badDuration in [0.0, -10.0, .nan, .infinity, -.infinity] {
            #expect(rules.boundedProgrammeTime(forSourceTime: 25, sourceDuration: badDuration) == 0)
            #expect(rules.boundedSourceTime(forProgrammeTime: 25, sourceDuration: badDuration) == 0)
        }
    }

    @Test func keptSpansPreserveExactBinary64FractionalCutPoints() throws {
        // 30.0s pre-roll + 6.2s feature + 30.0s mid-roll + 10.0s feature:
        // In binary64, (30.0 + 6.2) - 30.0 == 6.200000000000003 > 6.2; preserving exact `duration`
        // ensures programme time 6.2 advances across the 30s mid-roll to 66.2s rather than stalling at 36.2s.
        let spans = try [
            #require(VodProgrammeSpan(sourceStart: 30.0, duration: 6.2)),
            #require(VodProgrammeSpan(sourceStart: 66.2, duration: 10.0)),
        ]
        let rules = VodClockRules(keptSpans: spans, sourceDuration: 76.2)

        #expect(rules.programmeDuration(sourceDuration: 76.2) == 6.2 + 10.0)
        #expect(rules.sourceTime(forProgrammeTime: 6.2.nextDown) == 30.0 + 6.2.nextDown)
        #expect(rules.sourceTime(forProgrammeTime: 6.2) == 66.2)
        #expect(rules.sourceTime(forProgrammeTime: 6.2.nextUp) == 66.2 + (6.2.nextUp - 6.2))
        #expect(rules.boundedSourceTime(forProgrammeTime: 6.2, sourceDuration: 76.2) == 66.2)
        #expect(rules.boundedProgrammeTime(forSourceTime: 36.2.nextDown, sourceDuration: 76.2) == 36.2.nextDown - 30.0)
        #expect(rules.boundedProgrammeTime(forSourceTime: 36.2, sourceDuration: 76.2) == 6.2)
        #expect(rules.boundedProgrammeTime(forSourceTime: 50.0, sourceDuration: 76.2) == 6.2)
        #expect(rules.boundedProgrammeTime(forSourceTime: 66.2, sourceDuration: 76.2) == 6.2)
    }
}
