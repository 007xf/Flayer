import Foundation
import Testing
@testable import Flayer

@Suite("What is made ready before the first film")
@MainActor struct RoomPreparationTests {
    @Test func onlyAWindowInUseAndLeftAloneIsPrepared() {
        func step(_ change: (inout RoomPreparation.State) -> Void = { _ in }, brings: Bool = false) -> RoomPreparation.Step {
            var state = RoomPreparation.State(isUsed: true, quiet: 5)
            change(&state)
            return RoomPreparation.step(state, launchBringsFilm: brings)
        }
        #expect(step() == .prepare)
        #expect(step(brings: true) == .never && step { $0.hasMedia = true } == .never)
        #expect(step { $0.isUsed = false } == .putOff)
        #expect(step { $0.quiet = 0.25 } == .wait(0.75) && step { $0.isMoving = true } == .wait(1))
    }

    /// The clock is the test's: every sleep is written down and ends at once.
    @MainActor private final class Rig {
        var state = RoomPreparation.State(isUsed: true, quiet: 0.4), sleeps: [TimeInterval] = [], prepared = 0, during: (() -> Void)?
        lazy var preparation = RoomPreparation(state: { self.state }, launchBringsFilm: { false }, sleep: { self.sleeps.append($0); self.during?(); try Task.checkCancellation() },
                                               prepare: { self.prepared += 1 })
        func settle() async { for _ in 0..<100 { await Task.yield() } }
    }

    @Test func itWaitsForASecondOfQuietAndHappensOnce() async {
        let rig = Rig()
        rig.during = { if rig.sleeps.count == 2 { rig.state.quiet = 1.0 } }
        rig.preparation.consider(); rig.preparation.consider()
        await rig.settle()
        #expect(rig.sleeps.count == 2 && rig.sleeps[0] == 1 && abs(rig.sleeps[1] - 0.6) < 1e-9 && rig.prepared == 1)
        rig.preparation.consider(); await rig.settle()
        #expect(rig.prepared == 1 && rig.sleeps.count == 2)
    }

    @Test func aWindowThatIsPutAwayIsPreparedWhenItIsUsedAgain() async {
        let rig = Rig()
        rig.state.quiet = 2
        rig.preparation.consider(); rig.preparation.putOff(); await rig.settle()
        #expect(rig.prepared == 0)
        rig.state.isUsed = false
        rig.preparation.consider(); await rig.settle()
        #expect(rig.prepared == 0 && !rig.preparation.isOver)
        rig.state.isUsed = true
        rig.preparation.consider(); await rig.settle()
        #expect(rig.prepared == 1)
    }

    @Test func aFilmThatIsThereFirstEndsIt() async {
        let rig = Rig()
        rig.state.hasMedia = true
        rig.preparation.consider(); await rig.settle()
        #expect(rig.prepared == 0 && rig.preparation.isOver)
        // Closed again: the next film finds it ready, after the same second.
        rig.state.hasMedia = false; rig.state.quiet = 2
        rig.preparation.consider(); await rig.settle()
        #expect(rig.prepared == 0)
        rig.preparation.renew(); await rig.settle()
        #expect(rig.prepared == 1 && rig.preparation.isOver)
    }
}
