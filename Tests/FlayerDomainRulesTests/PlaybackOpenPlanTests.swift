import Foundation
import Testing
import FlayerDomainRules

@Suite("PlaybackOpenPlan and PlaybackGenerationToken pure domain tests")
struct PlaybackOpenPlanTests {
    // Independent reference specification for differential testing.
    private static func referenceResolve(
        generation: PlaybackGenerationToken,
        explicitStartTime: Double?,
        savedResumePosition: Double?,
        duration: Double?,
        resumeEnabled: Bool,
        persistHistory: Bool,
        isLive: Bool,
        autoplay: Bool,
        resumeThreshold: Double,
        finishMargin: Double
    ) -> (start: Double, reason: PlaybackStartReason) {
        if isLive {
            return (0, .live)
        }
        if let explicit = explicitStartTime {
            guard explicit.isFinite, explicit > 0 else { return (0, .explicit) }
            if let duration, duration.isFinite, duration > 0 {
                return (min(explicit, duration), .explicit)
            }
            return (explicit, .explicit)
        }
        let threshold = (resumeThreshold.isFinite && resumeThreshold >= 0) ? resumeThreshold : 5.0
        let margin = (finishMargin.isFinite && finishMargin >= 0) ? finishMargin : 5.0
        if resumeEnabled && persistHistory,
           let saved = savedResumePosition,
           saved.isFinite,
           saved > threshold
        {
            if let duration, duration.isFinite, duration > 0 {
                if saved < duration && (duration - saved) >= margin {
                    return (saved, .resumed)
                }
            } else {
                return (saved, .resumed)
            }
        }
        return (0, .beginning)
    }

    @Test func generationTokenStalenessAndWraparound() {
        let g0 = PlaybackGenerationToken.initial
        let g1 = g0.next()
        let g2 = g1.next()

        #expect(g0.rawValue == 0)
        #expect(g1.rawValue == 1)
        #expect(g0 < g1 && g1 < g2)
        #expect(g1.isCurrent(relativeTo: g1))
        #expect(!g1.isStale(relativeTo: g1))
        #expect(g0.isStale(relativeTo: g1))
        #expect(g2.isStale(relativeTo: g1))

        #expect(!g1.isStale(relativeToAllowed: [g0, g1]))
        #expect(g2.isStale(relativeToAllowed: [g0, g1]))

        // Wrapping at UInt64.max never traps and marks previous generation stale.
        let maxToken = PlaybackGenerationToken(rawValue: UInt64.max)
        let wrapped = maxToken.next()
        #expect(wrapped == PlaybackGenerationToken.initial)
        #expect(maxToken.isStale(relativeTo: wrapped))
        #expect(wrapped.isCurrent(relativeTo: .initial))
    }

    @Test func resumeThresholdAndFinishMarginExactBoundaries() {
        let gen = PlaybackGenerationToken(rawValue: 7)

        // Resume threshold > 5s: 5.0 does not resume; > 5.0 resumes.
        #expect(!PlaybackOpenPlan.isResumable(position: 0, duration: 100))
        #expect(!PlaybackOpenPlan.isResumable(position: 4.999, duration: 100))
        #expect(!PlaybackOpenPlan.isResumable(position: 5.0, duration: 100))
        #expect(PlaybackOpenPlan.isResumable(position: 5.001, duration: 100))

        // Finish margin < 5s: remaining 5.0 resumes; remaining < 5.0 does not resume.
        #expect(PlaybackOpenPlan.isResumable(position: 94.999, duration: 100))
        #expect(PlaybackOpenPlan.isResumable(position: 95.0, duration: 100))
        #expect(!PlaybackOpenPlan.isResumable(position: 95.001, duration: 100))
        #expect(!PlaybackOpenPlan.isResumable(position: 100.0, duration: 100))
        #expect(!PlaybackOpenPlan.isResumable(position: 120.0, duration: 100))

        // Short clips <= 10s cannot satisfy both > 5s and remaining >= 5s.
        #expect(!PlaybackOpenPlan.isResumable(position: 5.0, duration: 10.0))
        #expect(!PlaybackOpenPlan.isResumable(position: 5.5, duration: 10.0))

        // Unknown duration (nil, <= 0, non-finite) does not reject valid > 5s position.
        for unknown in [nil, 0.0, -10.0, Double.nan, Double.infinity, -Double.infinity] as [Double?] {
            #expect(PlaybackOpenPlan.isResumable(position: 12.0, duration: unknown))
            #expect(!PlaybackOpenPlan.isResumable(position: 5.0, duration: unknown))
        }

        // Non-finite saved positions never resume.
        for bad in [Double.nan, Double.infinity, -Double.infinity, -10.0, -0.0] {
            let plan = PlaybackOpenPlan.resolve(generation: gen, savedResumePosition: bad, duration: 100)
            #expect(plan.effectiveStartTime == 0 && plan.effectiveStartTime.sign == .plus)
            #expect(plan.startReason == .beginning)
        }
    }

    @Test func precedenceBetweenLiveExplicitResumeAndHistoryFlags() {
        let gen = PlaybackGenerationToken(rawValue: 42)

        // Live wins over explicit and saved positions.
        let livePlan = PlaybackOpenPlan.resolve(
            generation: gen,
            explicitStartTime: 30,
            savedResumePosition: 45,
            duration: 100,
            isLive: true
        )
        #expect(livePlan.effectiveStartTime == 0 && livePlan.startReason == .live)
        #expect(livePlan.isCurrent(relativeTo: gen))
        #expect(livePlan.isStale(relativeTo: gen.next()))

        // Explicit start = 0 overrides valid saved resume position (never falls back).
        let restartPlan = PlaybackOpenPlan.resolve(
            generation: gen,
            explicitStartTime: 0,
            savedResumePosition: 45,
            duration: 100
        )
        #expect(restartPlan.effectiveStartTime == 0 && restartPlan.startReason == .explicit)

        // Explicit start <= 5s or within finish margin is honored (clamped to duration).
        let earlyExplicit = PlaybackOpenPlan.resolve(
            generation: gen,
            explicitStartTime: 2.5,
            savedResumePosition: 45,
            duration: 100
        )
        #expect(earlyExplicit.effectiveStartTime == 2.5 && earlyExplicit.startReason == .explicit)

        let nearEndExplicit = PlaybackOpenPlan.resolve(
            generation: gen,
            explicitStartTime: 98.0,
            savedResumePosition: 45,
            duration: 100
        )
        #expect(nearEndExplicit.effectiveStartTime == 98.0 && nearEndExplicit.startReason == .explicit)

        let clampedExplicit = PlaybackOpenPlan.resolve(
            generation: gen,
            explicitStartTime: 180.0,
            duration: 100
        )
        #expect(clampedExplicit.effectiveStartTime == 100.0 && clampedExplicit.startReason == .explicit)

        // Disabling resume or history persistence suppresses saved resume.
        let noResume = PlaybackOpenPlan.resolve(
            generation: gen,
            savedResumePosition: 45,
            duration: 100,
            resumeEnabled: false
        )
        #expect(noResume.effectiveStartTime == 0 && noResume.startReason == .beginning)

        let noHistory = PlaybackOpenPlan.resolve(
            generation: gen,
            savedResumePosition: 45,
            duration: 100,
            persistHistory: false
        )
        #expect(noHistory.effectiveStartTime == 0 && noHistory.startReason == .beginning)
    }

    @Test func lateDurationRefinementOnlyResetsResumedNearEnd() {
        let gen = PlaybackGenerationToken(rawValue: 9)
        let resumed = PlaybackOpenPlan.resolve(generation: gen, savedResumePosition: 97, duration: nil)
        #expect(resumed.startReason == .resumed && resumed.effectiveStartTime == 97)
        #expect(resumed.shouldResetToBeginning(knownDuration: 100))

        let reset = resumed.refined(forKnownDuration: 100)
        #expect(reset.effectiveStartTime == 0 && reset.startReason == .beginning && reset.generation == gen)
        #expect(reset.refined(forKnownDuration: 100) == reset)

        let kept = resumed.refined(forKnownDuration: 200)
        #expect(kept == resumed)

        // Explicit start near end must not be reset when duration arrives.
        let explicit = PlaybackOpenPlan.resolve(generation: gen, explicitStartTime: 97, duration: nil)
        #expect(!explicit.shouldResetToBeginning(knownDuration: 100))
        #expect(explicit.refined(forKnownDuration: 100) == explicit)

        // Direct finish-margin predicate matches saveResume near-end semantics (< 5s remaining).
        #expect(!PlaybackOpenPlan.isWithinFinishMargin(position: 94.999, duration: 100))
        #expect(!PlaybackOpenPlan.isWithinFinishMargin(position: 95.0, duration: 100))
        #expect(PlaybackOpenPlan.isWithinFinishMargin(position: 95.001, duration: 100))
        #expect(PlaybackOpenPlan.isWithinFinishMargin(position: 100.0, duration: 100))
        #expect(PlaybackOpenPlan.isWithinFinishMargin(position: 2.0, duration: 4.0))
        #expect(!PlaybackOpenPlan.isWithinFinishMargin(position: 98.0, duration: nil))
        #expect(!PlaybackOpenPlan.isWithinFinishMargin(position: 98.0, duration: 0))
        #expect(!PlaybackOpenPlan.isWithinFinishMargin(position: 98.0, duration: .infinity))
        #expect(!PlaybackOpenPlan.isWithinFinishMargin(position: .nan, duration: 100))
    }

    @Test func seededPropertyAndDifferentialResolutionInvariants() {
        let seed = DomainFuzzSeed.resolve(default: 0x504C_414E_5052_4F50)
        var rng = SeededLCG(seed: seed)

        for iter in 0..<1_000 {
            let gen = PlaybackGenerationToken(rawValue: rng.next())
            let explicit: Double? = rng.nextBool(probability: 0.35) ? rng.nextInterestingDouble() : nil
            let saved: Double? = rng.nextBool(probability: 0.8) ? rng.nextInterestingDouble() : nil
            let duration: Double? = rng.nextBool(probability: 0.75) ? rng.nextInterestingDouble() : nil
            let resumeEnabled = rng.nextBool()
            let persistHistory = rng.nextBool()
            let isLive = rng.nextBool(probability: 0.15)
            let autoplay = rng.nextBool()
            let threshold = rng.nextBool(probability: 0.8) ? 5.0 : rng.nextInterestingDouble()
            let margin = rng.nextBool(probability: 0.8) ? 5.0 : rng.nextInterestingDouble()

            let plan = PlaybackOpenPlan.resolve(
                generation: gen,
                explicitStartTime: explicit,
                savedResumePosition: saved,
                duration: duration,
                resumeEnabled: resumeEnabled,
                persistHistory: persistHistory,
                isLive: isLive,
                autoplay: autoplay,
                resumeThreshold: threshold,
                finishMargin: margin
            )

            let expected = Self.referenceResolve(
                generation: gen,
                explicitStartTime: explicit,
                savedResumePosition: saved,
                duration: duration,
                resumeEnabled: resumeEnabled,
                persistHistory: persistHistory,
                isLive: isLive,
                autoplay: autoplay,
                resumeThreshold: threshold,
                finishMargin: margin
            )

            #expect(
                plan.effectiveStartTime.isFinite && plan.effectiveStartTime >= 0 && plan.effectiveStartTime.sign == .plus,
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) invalid start=\(plan.effectiveStartTime)"
            )
            #expect(
                plan.effectiveStartTime == expected.start && plan.startReason == expected.reason,
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) explicit=\(String(describing: explicit)) saved=\(String(describing: saved)) duration=\(String(describing: duration)) got=(\(plan.effectiveStartTime),\(plan.startReason)) expected=\(expected)"
            )
            #expect(plan.generation == gen && plan.autoplay == autoplay)
            #expect(plan.isCurrent(relativeTo: gen) && plan.isStale(relativeTo: gen.next()))

            // Refinement idempotency across arbitrary discovered durations.
            let discovered = rng.nextInterestingDouble()
            let once = plan.refined(forKnownDuration: discovered, finishMargin: margin)
            let twice = once.refined(forKnownDuration: discovered, finishMargin: margin)
            #expect(
                once == twice,
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) refinement not idempotent for discovered=\(discovered)"
            )
        }
    }
}
