import AppKit
import Foundation
import Testing
@testable import Flayer

/// The tap-versus-hold machine for ← and →. Pure: time is a plain number, nothing sleeps.
@Suite("Flayer hold seek machine")
struct FlayerHoldSeekMachineTests {
    private let left: UInt16 = 123, right: UInt16 = 124, space: UInt16 = 49

    private enum Step {
        case down(UInt16, repeat: Bool = false, eligible: Bool = true, at: Double)
        case up(UInt16, at: Double)
        case tick(at: Double)
        case otherKey
        case cancel(FlayerHoldSeekMachine.CancelReason)
    }

    private typealias Action = FlayerHoldSeekMachine.Action

    private func run(_ steps: [(Step, Action)], sourceLocation: SourceLocation = #_sourceLocation) {
        var machine = FlayerHoldSeekMachine()
        for (index, (step, expected)) in steps.enumerated() {
            let actual: Action
            switch step {
            case .down(let key, let isRepeat, let eligible, let time): actual = machine.keyDown(key, isRepeat: isRepeat, eligible: eligible, at: time)
            case .up(let key, let time): actual = machine.keyUp(key, at: time)
            case .tick(let time): actual = machine.tick(at: time)
            case .otherKey: actual = machine.otherKeyDown()
            case .cancel(let reason): actual = machine.cancel(reason)
            }
            #expect(actual == expected, "step \(index): \(step)", sourceLocation: sourceLocation)
        }
    }

    @Test func aTapSeeksOnReleaseInBothDirections() {
        run([(.down(right, at: 0), .swallow), (.up(right, at: 0.12), .tapSeek(.forward))])
        run([(.down(left, at: 5), .swallow), (.up(left, at: 5.349), .tapSeek(.backward))])
    }

    @Test func theHoldBeginsAtTheDelayAndNotBefore() {
        let delay = FlayerHoldSeekMachine.holdDelay
        #expect(delay == 0.35)
        run([(.down(right, at: 10), .swallow),
             (.tick(at: 10.349), .swallow),
             (.tick(at: 10.5), .beginHold(.forward)),
             (.up(right, at: 11), .endHold)])
        run([(.down(left, at: 0), .swallow), (.tick(at: delay), .beginHold(.backward)), (.up(left, at: 2), .endHold)])
    }

    @Test func aRepeatAfterTheDelayBeginsTheHoldWhenTheTimerIsLate() {
        run([(.down(right, at: 0), .swallow),
             (.down(right, repeat: true, at: 0.2), .swallow),
             (.down(right, repeat: true, at: 0.36), .beginHold(.forward)),
             (.up(right, at: 0.5), .endHold)])
    }

    @Test func repeatsAreSwallowedWhilePendingAndHolding() {
        run([(.down(right, at: 0), .swallow),
             (.down(right, repeat: true, at: 0.1), .swallow),
             (.tick(at: 0.35), .beginHold(.forward)),
             (.down(right, repeat: true, at: 0.4), .swallow),
             (.down(right, repeat: true, at: 0.5), .swallow),
             (.up(right, at: 0.6), .endHold),
             (.up(right, at: 0.6), .passThrough)])
    }

    @Test func aReleaseThatOutrunsALateTimerStillSeeks() {
        run([(.down(right, at: 0), .swallow), (.up(right, at: 0.4), .tapSeek(.forward))])
    }

    @Test func anotherKeyDropsAPendingPressWithoutATap() {
        run([(.down(right, at: 0), .swallow),
             (.otherKey, .swallow),
             (.tick(at: 0.5), .swallow),
             (.down(right, repeat: true, at: 0.1), .swallow),
             (.up(right, at: 0.2), .swallow),
             (.up(right, at: 0.3), .passThrough),
             (.down(right, at: 1), .swallow),
             (.up(right, at: 1.1), .tapSeek(.forward))])
    }

    @Test func anotherKeyEndsARunningHold() {
        run([(.down(left, at: 0), .swallow),
             (.tick(at: 0.35), .beginHold(.backward)),
             (.otherKey, .endHold),
             (.down(left, repeat: true, at: 0.5), .swallow),
             (.up(left, at: 0.7), .swallow),
             (.otherKey, .swallow)])
    }

    @Test func aSecondArrowCancelsTheFirstAndStartsItsOwnPress() {
        run([(.down(left, at: 0), .swallow),
             (.down(right, at: 0.1), .swallow),
             (.up(left, at: 0.15), .swallow),
             (.up(right, at: 0.2), .tapSeek(.forward))])
        run([(.down(left, at: 0), .swallow),
             (.tick(at: 0.35), .beginHold(.backward)),
             (.down(right, at: 0.5), .endHold),
             (.up(left, at: 0.6), .swallow),
             (.tick(at: 0.75), .swallow),
             (.tick(at: 1.0), .beginHold(.forward)),
             (.up(right, at: 1.5), .endHold)])
    }

    @Test func aKeyThatIsNotEligibleIsLeftToTheNormalPath() {
        // Shift or a binding to another command: the arrow goes through, repeats included, and its release too.
        run([(.down(right, eligible: false, at: 0), .passThrough),
             (.down(right, repeat: true, eligible: false, at: 0.5), .passThrough),
             (.up(right, at: 0.6), .passThrough)])
        run([(.up(space, at: 0), .passThrough)])
        var machine = FlayerHoldSeekMachine()
        #expect(machine.keyDown(space, isRepeat: false, eligible: true, at: 0) == .passThrough)
        #expect(!machine.isActive)
    }

    @Test func aModifierPressedDuringAPressCancelsIt() {
        run([(.down(right, at: 0), .swallow),
             (.down(right, repeat: true, eligible: false, at: 0.1), .passThrough),
             (.up(right, at: 0.2), .swallow)])
        run([(.down(right, at: 0), .swallow),
             (.tick(at: 0.35), .beginHold(.forward)),
             (.down(right, repeat: true, eligible: false, at: 0.5), .endHold)])
    }

    @Test func aLostKeyUpStartsOverInsteadOfStickingTheHold() {
        run([(.down(right, at: 0), .swallow),
             (.down(right, at: 3), .swallow),
             (.up(right, at: 3.1), .tapSeek(.forward))])
        run([(.down(right, at: 0), .swallow),
             (.tick(at: 0.35), .beginHold(.forward)),
             (.down(right, at: 4), .endHold),
             (.tick(at: 4.5), .beginHold(.forward)),
             (.up(right, at: 5), .endHold)])
    }

    @Test func aRepeatWithoutAPressBehindItIsSwallowed() {
        run([(.down(right, repeat: true, at: 3), .swallow), (.down(right, repeat: true, at: 3.1), .swallow), (.up(right, at: 3.2), .swallow)])
    }

    @Test func cancellationReasonsDecideWhetherTheKeyStaysIgnored() {
        // Focus lost: no key-up will come, nothing stays ignored.
        run([(.down(right, at: 0), .swallow),
             (.tick(at: 0.35), .beginHold(.forward)),
             (.cancel(.focusLost), .endHold),
             (.up(right, at: 1), .passThrough)])
        // Interrupted (an overlay, another media): the key is still down; its release does not become a tap.
        run([(.down(right, at: 0), .swallow),
             (.cancel(.interrupted), .swallow),
             (.up(right, at: 0.1), .swallow),
             (.up(right, at: 0.2), .passThrough)])
        run([(.down(left, at: 0), .swallow),
             (.tick(at: 0.35), .beginHold(.backward)),
             (.cancel(.interrupted), .endHold),
             (.down(left, repeat: true, at: 0.6), .swallow)])
        // The key state says it is up although no key-up came.
        run([(.down(left, at: 0), .swallow),
             (.tick(at: 0.35), .beginHold(.backward)),
             (.cancel(.missedKeyUp), .endHold),
             (.cancel(.missedKeyUp), .swallow)])
    }

    @Test func aTickWithNothingPendingDoesNothing() {
        run([(.tick(at: 5), .swallow)])
    }

    /// Random event sequences: a hold begins at most once before it ends, a tap never happens inside a hold, and a
    /// cancel always leaves nothing running. The seed is fixed; set FLAYER_PROPERTY_SEED to try another.
    @Test func randomSequencesNeverLeaveAHoldOpenOrTapInsideOne() {
        let seed = UInt64(ProcessInfo.processInfo.environment["FLAYER_PROPERTY_SEED"] ?? "") ?? 20_261_119
        var generator = LinearCongruential(seed: seed)
        for round in 0..<400 {
            var machine = FlayerHoldSeekMachine()
            var holdOpen = false
            var time = 0.0
            var log: [String] = []
            func observe(_ action: Action) -> Bool {
                switch action {
                case .beginHold:
                    if holdOpen { return false }
                    holdOpen = true
                case .endHold:
                    if !holdOpen { return false }
                    holdOpen = false
                case .tapSeek:
                    if holdOpen { return false }
                case .passThrough, .swallow: break
                }
                return true
            }
            for _ in 0..<40 {
                time += Double(generator.next() % 300) / 400
                let key = [left, right, space][Int(generator.next() % 3)]
                let kind = generator.next() % 7
                let action: Action
                switch kind {
                case 0, 1: action = machine.keyDown(key, isRepeat: false, eligible: generator.next() % 5 != 0, at: time); log.append("down \(key)")
                case 2: action = machine.keyDown(key, isRepeat: true, eligible: generator.next() % 5 != 0, at: time); log.append("repeat \(key)")
                case 3, 4: action = machine.keyUp(key, at: time); log.append("up \(key)")
                case 5: action = machine.tick(at: time); log.append("tick")
                default: action = generator.next() % 2 == 0 ? machine.otherKeyDown() : machine.cancel([.focusLost, .interrupted, .missedKeyUp][Int(generator.next() % 3)]); log.append("other/cancel")
                }
                #expect(observe(action), "seed \(seed) round \(round): \(log) -> \(action)")
                if machine.isHolding { #expect(holdOpen, "seed \(seed) round \(round): holding without a begin") }
            }
            let closing = machine.cancel(.focusLost)
            #expect(observe(closing) && !holdOpen && !machine.isActive, "seed \(seed) round \(round): a cancel left something running")
        }
    }
}

private struct LinearCongruential {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 33
    }
}

/// A manual clock with timers: nothing runs until the test advances time.
@MainActor
final class ManualHoldClock {
    private(set) var now = 100.0
    var keyDown = true
    private struct Timer { var id: Int; var due: Double; var interval: Double; var repeats: Bool; var fire: @MainActor () -> Void }
    private var timers: [Timer] = []
    private var nextID = 0
    var pendingTimers: Int { timers.count }

    var environment: FlayerHoldSeekDriver.Environment {
        .init(now: { [unowned self] in now },
              schedule: { [unowned self] delay, repeats, fire in
                  let id = nextID
                  nextID += 1
                  timers.append(Timer(id: id, due: now + delay, interval: delay, repeats: repeats, fire: fire))
                  return { [weak self] in self?.timers.removeAll { $0.id == id } }
              },
              isKeyDown: { [unowned self] _ in keyDown })
    }

    /// Moves time forward and fires every timer that falls due, in order.
    func advance(by seconds: Double) {
        let target = now + seconds
        while let next = timers.filter({ $0.due <= target }).min(by: { $0.due < $1.due }) {
            now = max(now, next.due)
            if next.repeats, let index = timers.firstIndex(where: { $0.id == next.id }) { timers[index].due += next.interval }
            else { timers.removeAll { $0.id == next.id } }
            next.fire()
        }
        now = target
    }
}

/// The driver on top of the machine: timers, the session calls and the key state, with a manual clock.
@Suite("Flayer hold seek driver", .serialized)
@MainActor struct FlayerHoldSeekDriverTests {
    private let left: UInt16 = 123, right: UInt16 = 124, space: UInt16 = 49

    private func fixture(preferences: FlayerPreferences = FlayerPreferences(), builtInKeysOff: Bool = false) throws
        -> (FlayerHoldSeekDriver, FlayerSession, PlaybackCoordinator, ManualHoldClock, URL) {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-hold-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        session.customBinding = { _ in nil }
        let clock = ManualHoldClock()
        let driver = FlayerHoldSeekDriver(session: session, environment: clock.environment, preferences: { preferences }, builtInKeysOff: { builtInKeysOff })
        return (driver, session, c, clock, folder)
    }

    private func key(_ code: UInt16, isRepeat: Bool = false, up: Bool = false, flags: NSEvent.ModifierFlags? = nil) throws -> NSEvent {
        let arrow = code == left || code == right
        let modifiers = flags ?? (arrow ? [.numericPad, .function] : [])
        return try #require(NSEvent.keyEvent(with: up ? .keyUp : .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                                             context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: isRepeat, keyCode: code))
    }

    func fixtureForPausedHold() throws -> (FlayerHoldSeekDriver, FlayerSession, PlaybackCoordinator, ManualHoldClock, URL) { try fixture() }
    func holdKey(_ code: UInt16, isRepeat: Bool = false, up: Bool = false) throws -> NSEvent { try key(code, isRepeat: isRepeat, up: up) }
    func finishHold(_ c: PlaybackCoordinator, _ folder: URL) async { await finish(c, folder) }

    private func finish(_ c: PlaybackCoordinator, _ folder: URL) async {
        await c.shutdown(); c.library.close()
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func aTapSeeksOnReleaseAndATapWithNothingOpenSaysSo() async throws {
        let (driver, session, c, clock, folder) = try fixture()
        defer { Task { await finish(c, folder) } }
        #expect(try driver.keyDown(key(right), routedToPlayer: true))
        #expect(session.ui.osd == nil, "the seek waits for the release")
        #expect(clock.pendingTimers == 1)
        clock.advance(by: 0.1)
        #expect(try driver.keyUp(key(right, up: true)))
        #expect(clock.pendingTimers == 0)
        #expect(session.ui.osd?.text == FlayerL10n.display(FlayerSeekRefusal.noMedia.message), "the old open-media wording, not 'not seekable'")
        #expect(!driver.machine.isActive)
    }

    @Test func holdingPastTheDelayBeginsTheHoldAndAnUnstartedOneShowsItsReason() async throws {
        let (driver, session, c, clock, folder) = try fixture()
        defer { Task { await finish(c, folder) } }
        #expect(try driver.keyDown(key(right), routedToPlayer: true))
        clock.advance(by: 0.34)
        #expect(driver.machine.isPending)
        clock.advance(by: 0.01)
        #expect(driver.machine.isHolding)
        #expect(!driver.hasStartedHold, "nothing is playing: the coordinator refuses")
        #expect(session.ui.holdIndicator == nil)
        #expect(session.ui.osd?.symbol == "exclamationmark.triangle")
        // Repeats are swallowed; the release ends the hold and is no tap.
        #expect(try driver.keyDown(key(right, isRepeat: true), routedToPlayer: true))
        let osd = session.ui.osd
        #expect(try driver.keyUp(key(right, up: true)))
        #expect(!driver.machine.isActive && session.ui.osd == osd)
        #expect(clock.pendingTimers == 0)
    }

    @Test func theWatchdogEndsAHoldWhoseKeyUpWasLost() async throws {
        let (driver, _, c, clock, folder) = try fixture()
        defer { Task { await finish(c, folder) } }
        #expect(try driver.keyDown(key(left), routedToPlayer: true))
        clock.advance(by: 0.35)
        #expect(driver.machine.isHolding)
        clock.advance(by: FlayerHoldSeekDriver.watchdogInterval)
        #expect(driver.machine.isHolding, "the key is still down")
        clock.keyDown = false
        clock.advance(by: FlayerHoldSeekDriver.watchdogInterval)
        #expect(!driver.machine.isActive)
        #expect(clock.pendingTimers == 0)
    }

    @Test func aKeyStateThatSaidUpAtThePressIsNotTrusted() async throws {
        let (driver, _, c, clock, folder) = try fixture()
        defer { Task { await finish(c, folder) } }
        clock.keyDown = false   // the state is unavailable here: it never says down
        #expect(try driver.keyDown(key(left), routedToPlayer: true))
        clock.advance(by: 0.35)
        #expect(driver.machine.isHolding, "the timer begins the hold regardless")
        clock.advance(by: 2)
        #expect(driver.machine.isHolding, "only a key-up ends it")
        #expect(try driver.keyUp(key(left, up: true)))
        #expect(!driver.machine.isActive)
    }

    @Test func aKeyThatWentUpBeforeTheTimerNeverBeginsAHold() async throws {
        let (driver, _, c, clock, folder) = try fixture()
        defer { Task { await finish(c, folder) } }
        #expect(try driver.keyDown(key(right), routedToPlayer: true))
        clock.keyDown = false
        clock.advance(by: 0.35)
        #expect(!driver.machine.isActive)
        #expect(!driver.hasStartedHold)
    }

    @Test func anotherKeyCancelsThePressAndStillReachesTheNormalPath() async throws {
        let (driver, session, c, clock, folder) = try fixture()
        defer { Task { await finish(c, folder) } }
        #expect(try driver.keyDown(key(right), routedToPlayer: true))
        #expect(try !driver.keyDown(key(space), routedToPlayer: true), "Space is not the machine's")
        #expect(!driver.machine.isActive)
        #expect(clock.pendingTimers == 0)
        #expect(try driver.keyUp(key(right, up: true)), "the release of the cancelled press is swallowed")
        #expect(session.ui.osd == nil, "no tap")
    }

    @Test func focusLossOrAnOverlayEndsThePress() async throws {
        let (driver, _, c, clock, folder) = try fixture()
        defer { Task { await finish(c, folder) } }
        #expect(try driver.keyDown(key(right), routedToPlayer: true))
        clock.advance(by: 0.35)
        driver.cancel(.focusLost)
        #expect(!driver.machine.isActive && clock.pendingTimers == 0)
        #expect(try driver.keyDown(key(left), routedToPlayer: true))
        driver.cancel(.interrupted)
        #expect(clock.pendingTimers == 0)
        #expect(try driver.keyUp(key(left, up: true)))
        #expect(!driver.machine.isActive)
    }

    @Test func aFocusedControlAnOverlayOrAModifierNeverEntersTheMachine() async throws {
        let (driver, _, c, clock, folder) = try fixture()
        defer { Task { await finish(c, folder) } }
        #expect(try !driver.keyDown(key(right), routedToPlayer: false), "the router says a control owns the key")
        #expect(try !driver.keyDown(key(right, flags: [.numericPad, .function, .shift]), routedToPlayer: true), "Shift+arrow keeps the long step")
        #expect(try !driver.keyDown(key(left, flags: [.numericPad, .function, .command]), routedToPlayer: true))
        #expect(try !driver.keyUp(key(right, up: true)))
        #expect(!driver.machine.isActive && clock.pendingTimers == 0)
    }

    @Test func withTheSwitchOffTheArrowsBehaveAsBefore() async throws {
        var preferences = FlayerPreferences()
        preferences.holdArrowScrub = false
        let (driver, _, c, clock, folder) = try fixture(preferences: preferences)
        defer { Task { await finish(c, folder) } }
        #expect(try !driver.keyDown(key(right), routedToPlayer: true))
        #expect(try !driver.keyDown(key(right, isRepeat: true), routedToPlayer: true), "key repeat keeps seeking")
        #expect(try !driver.keyUp(key(right, up: true)))
        #expect(clock.pendingTimers == 0 && !driver.machine.isActive)
    }

    @Test func bindingsDecideWhetherTheArrowIsASeekStep() async throws {
        let (driver, session, c, clock, folder) = try fixture()
        defer { Task { await finish(c, folder) } }
        let catalog = try #require(c.commandRuntime?.catalog)
        let forward = try #require(catalog.records.first { $0.action?.name == "seekRelative" && ($0.action?.number ?? 0) > 0 })
        let backward = try #require(catalog.records.first { $0.action?.name == "seekRelative" && ($0.action?.number ?? 0) < 0 })
        let other = try #require(catalog.records.first { $0.action?.name != "seekRelative" && $0.action != nil })

        // The classic layout binds ← and → to the seek commands: same direction, so tap and hold stay.
        session.customBinding = { $0.keyCode == 124 ? FlayerCommandID(rawValue: forward.id) : FlayerCommandID(rawValue: backward.id) }
        #expect(try driver.keyDown(key(right), routedToPlayer: true))
        #expect(try driver.keyUp(key(right, up: true)))
        #expect(try driver.keyDown(key(left), routedToPlayer: true))
        #expect(try driver.keyUp(key(left, up: true)))
        // A seek command of the other direction, or any other command, takes the key as before.
        session.customBinding = { _ in FlayerCommandID(rawValue: backward.id) }
        #expect(try !driver.keyDown(key(right), routedToPlayer: true))
        session.customBinding = { _ in FlayerCommandID(rawValue: other.id) }
        #expect(try !driver.keyDown(key(left), routedToPlayer: true))
        #expect(clock.pendingTimers == 0 && !driver.machine.isActive)
    }

    @Test func withTheBuiltInKeysOffAndNothingBoundThereIsNoSeekStepToTap() async throws {
        let (driver, session, c, clock, folder) = try fixture(builtInKeysOff: true)
        defer { Task { await finish(c, folder) } }
        session.customBinding = { _ in nil }
        #expect(try !driver.keyDown(key(right), routedToPlayer: true))
        #expect(clock.pendingTimers == 0 && !driver.machine.isActive)
    }

    /// The real path with real playback: the pill appears while the key is held and goes with the release.
    @Test(.timeLimit(.minutes(1)))
    func holdingShowsThePillWhileTheKeyIsDownAndReleasingClearsIt() async throws {
        let (driver, session, c, clock, folder) = try fixture()
        defer { Task { await finish(c, folder) } }
        let media = folder.appendingPathComponent("hold.wav")
        let rate = 16_000
        try Data(SurroundFixtures.wav(channels: 1, rate: rate, data: [UInt8](repeating: 0, count: 120 * rate * 2))).write(to: media)
        try await c.open(.init(source: .url(media), enginePreference: .mpv))
        while c.model.phase != .playing { await FlayerObservation.nextChange { _ = c.model.phase } }

        #expect(try driver.keyDown(key(right), routedToPlayer: true))
        clock.advance(by: 0.35)
        #expect(driver.hasStartedHold)
        #expect(session.ui.holdIndicator == FlayerHoldIndicator(direction: .forward, rate: 2))
        #expect(c.holdPlayback.direction == .forward)
        #expect(try driver.keyUp(key(right, up: true)))
        #expect(session.ui.holdIndicator == nil)
        await c.waitForHoldPlaybackToFinish()
        #expect(c.holdPlayback.direction == nil)
    }
}

extension FlayerHoldSeekDriverTests {
    /// Paused media: the coordinator refuses the 2x hold with .notPlaying; the held arrow steps by the seek step instead of
    /// showing "play first", once when the delay passes and again on each key repeat, as key repeat did before the hold.
    @Test(.timeLimit(.minutes(1)))
    func holdingAnArrowOnPausedMediaStepsByTheSeekStep() async throws {
        let (driver, session, c, clock, folder) = try fixtureForPausedHold()
        defer { Task { await finishHold(c, folder) } }
        let media = folder.appendingPathComponent("paused.wav")
        let rate = 16_000
        try Data(SurroundFixtures.wav(channels: 1, rate: rate, data: [UInt8](repeating: 0, count: 120 * rate * 2))).write(to: media)
        try await c.open(.init(source: .url(media), autoplay: false, startTime: 30, enginePreference: .mpv))
        while c.model.phase != .paused { await FlayerObservation.nextChange { _ = c.model.phase } }
        let start = c.model.position
        try #require(start > 25)
        let step = FlayerPreferences().seekStepShort

        #expect(try driver.keyDown(holdKey(124), routedToPlayer: true))
        clock.advance(by: FlayerHoldSeekMachine.holdDelay)
        #expect(!driver.hasStartedHold)
        while c.model.position < start + step - 0.5 { await FlayerObservation.nextChange { _ = c.model.position } }
        #expect(abs(c.model.position - (start + step)) < 1, "the playhead moved by one step")
        #expect(session.ui.osd?.text != FlayerL10n.display(FlayerHoldRefusal.notPlaying.message), "no 'play first' refusal")
        #expect(session.ui.holdIndicator == nil)

        #expect(try driver.keyDown(holdKey(124, isRepeat: true), routedToPlayer: true), "repeats keep stepping")
        while c.model.position < start + 2 * step - 0.5 { await FlayerObservation.nextChange { _ = c.model.position } }
        #expect(try driver.keyUp(holdKey(124, up: true)))
        #expect(!driver.machine.isActive)
        let settled = c.model.position
        #expect(try !driver.keyUp(holdKey(124, up: true)), "the release is no tap on top")
        #expect(c.model.position == settled)
    }
}

@Suite("Flayer hold indicator and chrome state")
@MainActor struct FlayerHoldIndicatorTests {
    @Test func theIndicatorNamesItsDirectionAndRate() {
        let forward = FlayerHoldIndicator(direction: .forward, rate: 2)
        let backward = FlayerHoldIndicator(direction: .backward, rate: 2)
        #expect(forward.symbol == "forward.fill" && backward.symbol == "backward.fill")
        #expect(forward.text == "2×" && backward.text == "2×")
        #expect(forward.accessibilityLabel != backward.accessibilityLabel)
        #expect(forward.accessibilityLabel.contains("2×"))
    }

    @Test func thePillSurfacesAreRegistered() {
        let names = FlayerRenderSurfaces.all.map(\.name)
        #expect(names.contains("osd-hold-forward") && names.contains("osd-hold-backward"))
    }

    @Test func theRunningPredicateCountsPlayingAndBufferingOnly() {
        let running: [FlayerPhase] = [.playing, .buffering(progress: nil), .buffering(progress: 0.4)]
        let notRunning: [FlayerPhase] = [.idle, .loading, .paused, .ended, .failed(.init(category: .decoderFailure, message: "Fixture")),
                                         .opening(.resolvingRoom), .opening(.startingPlayback)]
        for phase in running { #expect(phase.isRunning, "\(phase)") }
        for phase in notRunning { #expect(!phase.isRunning, "\(phase)") }
    }

    private func makeSession() throws -> (FlayerSession, PlaybackCoordinator, URL) {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-chrome-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        return (FlayerSession(controller: c), c, folder)
    }

    /// Chrome auto-hide, the subtitle lift and the quit confirmation follow running playback: while a source is
    /// opening or loading the controls stay, a short buffering stall hides them like playing does.
    @Test func chromeFollowsRunningPlaybackNotThePauseControl() async throws {
        let (session, c, folder) = try makeSession()
        defer { Task { await c.shutdown(); c.library.close(); try? FileManager.default.removeItem(at: folder) } }
        c.play()   // the user wants playback: an opening phase now shows the pause control
        let table: [(FlayerPhase, control: Bool, running: Bool)] = [
            (.opening(.resolvingRoom), true, false), (.loading, true, false), (.playing, true, true),
            (.buffering(progress: nil), true, true), (.paused, false, false), (.ended, false, false), (.idle, false, false)]
        for (phase, control, running) in table {
            c.model.phase = phase
            #expect(session.isPlaying == control, "\(phase) pause control")
            #expect(session.isPlaybackRunning == running, "\(phase) running")
            #expect(session.ui.isPlaying() == running, "\(phase) auto-hide input")
            #expect(FlayerUIState.shouldAutoHide(autoHide: true, playing: session.ui.isPlaying(), pointerInside: false, overlay: .none, keyboardFocused: false) == running)
        }
    }

    @Test func aRefusedSeekShowsItsReasonOnceASecond() async throws {
        let (session, c, folder) = try makeSession()
        defer { Task { await c.shutdown(); c.library.close(); try? FileManager.default.removeItem(at: folder) } }
        var now = 10.0
        c.playbackClock = { now }
        let text = FlayerL10n.display(FlayerSeekRefusal.noMedia.message)
        session.seekRelative(5)
        #expect(session.ui.osd?.text == text)
        let first = session.ui.osd
        session.ui.osd = nil
        session.seekRelative(5)   // key repeat inside the second: not shown again
        #expect(session.ui.osd == nil)
        now = 11.5
        session.seekRelative(-5)
        #expect(session.ui.osd?.text == text && session.ui.osd != first)
    }

    @Test func aHoldTheCoordinatorRefusesShowsNoPill() async throws {
        let (session, c, folder) = try makeSession()
        defer { Task { await c.shutdown(); c.library.close(); try? FileManager.default.removeItem(at: folder) } }
        let outcome = session.beginHoldPlayback(.forward)
        if case .started = outcome { Issue.record("nothing is open: the hold must be refused") }
        #expect(session.ui.holdIndicator == nil)
        #expect(session.ui.osd != nil)
        session.endHoldPlayback()   // without a begin it does nothing
        #expect(session.ui.holdIndicator == nil)
    }
}

@Suite("Flayer hold key table and settings")
@MainActor struct FlayerHoldKeyTableTests {
    @Test func theShortcutDocumentListsTheHoldKeys() throws {
        let text = FlayerShortcutsDocument.render(catalog: try CommandCatalog())
        #expect(text.contains("| Hold → | Hold to fast-forward (2×, ends on release) | 长按快进（2×，松开恢复） |"))
        #expect(text.contains("| Hold ← | Hold to rewind (about 2×, ends on release) | 长按倒放（约 2×，松开恢复） |"))
        #expect(text.contains("Hold → / ← to change speed"))
    }

    @Test func theHoldRowsFollowTheArrowKeys() {
        #expect(FlayerBuiltInHoldKey.forward.chordKey == FlayerBuiltInKey.seekForward.chordKeys[0])
        #expect(FlayerBuiltInHoldKey.backward.chordKey == FlayerBuiltInKey.seekBack.chordKeys[0])
        #expect(FlayerHoldSeekMachine.direction(of: FlayerBuiltInKey.seekForward.keyCodes[0]) == .forward)
        #expect(FlayerHoldSeekMachine.direction(of: FlayerBuiltInKey.seekBack.keyCodes[0]) == .backward)
    }

    @Test func theSettingsPaneBindsTheSwitchToThePreference() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let pane = try String(contentsOf: root.appendingPathComponent("Sources/Flayer/Flayer/Settings/FlayerKeyBindingsPane.swift"), encoding: .utf8)
        #expect(pane.contains("$store.value.holdArrowScrub"))
        #expect(pane.contains("FL(\"长按 → / ← 变速播放\")"))
        let controller = try String(contentsOf: root.appendingPathComponent("Sources/Flayer/Flayer/Window/FlayerWindowController.swift"), encoding: .utf8)
        #expect(controller.contains("matching: [.keyDown, .keyUp]"), "the key monitor must see releases")
    }

    @Test func theNewTextsAreTranslatedInEveryLanguage() {
        let keys = ["长按 →", "长按 ←", "长按快进（2×，松开恢复）", "长按倒放（约 2×，松开恢复）", "长按 → / ← 变速播放"]
        for language in FlayerL10n.Language.allCases where language != .zhHans {
            for key in keys {
                let translated = FlayerL10n.translation(of: key, in: language)
                #expect(translated != nil && translated != key, "\(language.rawValue): \(key)")
            }
        }
    }
}
