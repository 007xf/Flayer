import Testing
@testable import Flayer

@Suite("Hold playback planning")
struct FlayerScrubPlannerTests {
    @Test func relativeSeekDistinguishesLoadingLiveAndNonSeekableMedia() {
        #expect(FlayerSeekRefusal.reason(
            phase: .opening(.fetchingStreams), canSeek: false, isLive: false, hasSeekableWindow: false
        ) == .loading)
        #expect(FlayerSeekRefusal.reason(
            phase: .loading, canSeek: false, isLive: true, hasSeekableWindow: false
        ) == .loading)
        #expect(FlayerSeekRefusal.reason(
            phase: .playing, canSeek: true, isLive: true, hasSeekableWindow: false
        ) == .liveWithoutSeekableWindow)
        #expect(FlayerSeekRefusal.reason(
            phase: .buffering(progress: nil), canSeek: false, isLive: true, hasSeekableWindow: true
        ) == .liveWithoutSeekableWindow)
        #expect(FlayerSeekRefusal.reason(
            phase: .paused, canSeek: false, isLive: false, hasSeekableWindow: false
        ) == .notSeekable)
        #expect(FlayerSeekRefusal.reason(
            phase: .loading, canSeek: true, isLive: false, hasSeekableWindow: false
        ) == nil)
        #expect(FlayerSeekRefusal.reason(
            phase: .playing, canSeek: true, isLive: true, hasSeekableWindow: true
        ) == nil)
    }

    @Test func holdRequiresPlaybackAndTheDirectionSpecificCapability() {
        #expect(refusal(isSwitching: true) == .qualitySwitch)
        #expect(refusal(phase: .paused) == .notPlaying)
        #expect(refusal(phase: .loading) == .notPlaying)
        #expect(refusal(phase: .ended) == .notPlaying)
        #expect(refusal(phase: .buffering(progress: 0.5)) == nil)
        #expect(refusal(canSeek: false) == nil)
        #expect(refusal(canChangeRate: false) == .rateUnavailable)
        #expect(refusal(.backward, canSeek: false) == .notSeekable)
        #expect(refusal(.backward, canChangeRate: false) == nil)
        #expect(refusal(.backward, position: 0) == .atBeginning)
    }

    @Test func liveForwardNeedsContiguousSeekableBufferAndEndsNearItsEdge() {
        let window = 10.0...20.0
        #expect(refusal(isLive: true, cacheSeconds: 5) == .liveWithoutSeekableWindow)
        #expect(refusal(canSeek: false, isLive: true, window: window) == .liveWithoutSeekableWindow)
        #expect(refusal(isLive: true, window: window, position: 9) == .liveWithoutSeekableWindow)
        #expect(refusal(.backward, isLive: true, window: window) == .liveReverse)
        #expect(refusal(isLive: true, window: window, cacheSeconds: 2.75) == .liveBufferTooShort)
        #expect(refusal(isLive: true, window: window, cacheSeconds: 3) == nil)
        #expect(refusal(isLive: true, window: window, cacheSeconds: 8, position: 17.25) == .liveBufferTooShort)
        #expect(!FlayerScrubPlanner.reachedLiveEdge(seekableRange: window, cacheSeconds: nil, position: 18.75))
        #expect(FlayerScrubPlanner.reachedLiveEdge(seekableRange: window, cacheSeconds: nil, position: 19))
        #expect(FlayerScrubPlanner.reachedLiveEdge(seekableRange: window, cacheSeconds: 0.75, position: 17))
        #expect(!FlayerScrubPlanner.reachedLiveEdge(seekableRange: nil, cacheSeconds: 0.75, position: 17))
    }

    @Test func rewindCoalescesBusyTicksAndClampsAtTheBeginning() {
        var time = 100.0
        var planner = FlayerScrubPlanner(startPosition: 5, now: { time })

        time = 100.25
        let first = planner.beginTick()
        #expect(first == 4.5)
        time = 101
        let busy = planner.beginTick()
        #expect(busy == nil)

        planner.endTick()
        let next = planner.beginTick()
        #expect(next == 3)
        planner.endTick()
        time = 101.125
        #expect(planner.rewindTarget() == 2.75)
        time = 103
        let beginning = planner.beginTick()
        #expect(beginning == 0)
        planner.endTick()
        time = 104
        let atBeginning = planner.beginTick()
        #expect(atBeginning == nil)
    }

    private func refusal(
        _ direction: FlayerHoldDirection = .forward, phase: FlayerPhase = .playing,
        isSwitching: Bool = false, canSeek: Bool = true, canChangeRate: Bool = true,
        isLive: Bool = false, window: ClosedRange<Double>? = nil,
        cacheSeconds: Double? = nil, position: Double = 15
    ) -> FlayerHoldRefusal? {
        FlayerScrubPlanner.refusal(
            for: direction, phase: phase, isSwitching: isSwitching, canSeek: canSeek,
            canChangeRate: canChangeRate, isLive: isLive, seekableRange: window,
            cacheSeconds: cacheSeconds, position: position
        )
    }
}
