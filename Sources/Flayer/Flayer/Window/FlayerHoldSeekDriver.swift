import AppKit
import CoreGraphics

/// Carries out what `FlayerHoldSeekMachine` decides for the player window's ← and → keys: it owns the machine, the
/// timer that ends the tap window, the watchdog for a lost key-up and the calls into the session. The clock, the timers
/// and the physical key state are injected, so tests drive it with a manual clock and no real time.
@MainActor
final class FlayerHoldSeekDriver {
    typealias Cancel = () -> Void

    struct Environment {
        /// Monotonic seconds.
        var now: () -> Double
        /// Runs `fire` after `delay` seconds (and again every `delay` seconds when `repeats`); returns how to cancel it.
        var schedule: (_ delay: TimeInterval, _ repeats: Bool, _ fire: @escaping @MainActor () -> Void) -> Cancel
        /// Whether the system says the key is physically down right now.
        var isKeyDown: (UInt16) -> Bool

        static let system = Environment(
            now: { ProcessInfo.processInfo.systemUptime },
            schedule: { delay, repeats, fire in
                let timer = Timer(timeInterval: delay, repeats: repeats) { _ in MainActor.assumeIsolated { fire() } }
                RunLoop.main.add(timer, forMode: .common)
                return { timer.invalidate() }
            },
            isKeyDown: { CGEventSource.keyState(.combinedSessionState, key: CGKeyCode($0)) })
    }

    /// How often the physical key is checked while a hold runs.
    static let watchdogInterval: TimeInterval = 0.25

    private let session: FlayerSession
    private let environment: Environment
    private let preferences: @MainActor () -> FlayerPreferences
    private let builtInKeysOff: @MainActor () -> Bool
    private(set) var machine = FlayerHoldSeekMachine()
    /// What a tap of the pending key does: the seek step it resolved to when it went down.
    private var tap: (() -> Void)?
    private var delayCancel: Cancel?
    private var delayStart: Double?
    private var watchdogCancel: Cancel?
    /// The system key state answered "down" when the press arrived, so a later "up" can be believed. If it did not,
    /// the state is unavailable here (no permission) and only key-up events end the press.
    private var keyStateTrusted = false
    /// The coordinator accepted the hold (it may have refused it with an OSD).
    private(set) var hasStartedHold = false
    /// The hold was refused because nothing is playing (paused, nothing open): the held key steps like a tap, once
    /// when the delay passes and again on every key repeat, as the arrows did before the hold existed.
    private var steppingTap: (() -> Void)?

    /// `builtInKeysOff`: 停用 Flayer 内置单键快捷键 is on (by default read from the session's options).
    init(session: FlayerSession, environment: Environment = .system,
         preferences: @escaping @MainActor () -> FlayerPreferences = { FlayerPreferencesStore.shared.value },
         builtInKeysOff: (@MainActor () -> Bool)? = nil) {
        self.session = session
        self.environment = environment
        self.preferences = preferences
        self.builtInKeysOff = builtInKeysOff ?? { [unowned session] in session.ui.options.ignoreDefaultShortcuts }
    }

    deinit {
        delayCancel?()
        watchdogCancel?()
    }

    // MARK: - Events

    /// A key-down in the player window. `routedToPlayer`: the router says the player owns the key (no focused control,
    /// overlay or text field). Returns true when the event is consumed.
    func keyDown(_ event: NSEvent, routedToPlayer: Bool) -> Bool {
        let code = event.keyCode
        guard let direction = FlayerHoldSeekMachine.direction(of: code) else {
            if machine.isActive { apply(machine.otherKeyDown()) }
            return false
        }
        let candidate = routedToPlayer ? resolveTap(for: event, direction: direction) : nil
        let wasPending = machine.isPending
        let action = machine.keyDown(code, isRepeat: event.isARepeat, eligible: candidate != nil, at: environment.now())
        if case .pending(let key, _) = machine.phase, key == code {
            tap = candidate
            if !wasPending || delayStart == nil { keyStateTrusted = environment.isKeyDown(code) }
        }
        let consumed = apply(action)
        if event.isARepeat, action == .swallow, machine.isHolding, let step = steppingTap {
            session.ui.noteActivity()
            step()
        }
        return consumed
    }

    func keyUp(_ event: NSEvent) -> Bool {
        apply(machine.keyUp(event.keyCode, at: environment.now()))
    }

    /// The window or the app lost the keyboard, an overlay opened, the media changed. Ends a running hold.
    func cancel(_ reason: FlayerHoldSeekMachine.CancelReason) {
        apply(machine.cancel(reason))
    }

    /// The preferences changed: with 长按 → / ← 变速播放 off, a pending or running press is cleared at once.
    func preferencesChanged() {
        if machine.isActive, !preferences().holdArrowScrub { apply(machine.cancel(.disabled)) }
    }

    // MARK: - Resolving the tap

    /// The tap of a bare arrow: the same step the key has without the hold. nil when the key is not a plain seek
    /// (a modifier is down, another command is bound to it, the built-in keys are off, the switch is off), so it goes
    /// through the normal key path.
    private func resolveTap(for event: NSEvent, direction: FlayerHoldDirection) -> (() -> Void)? {
        let prefs = preferences()
        guard prefs.holdArrowScrub, FlayerKeyRouting.chordModifiers(event.modifierFlags).isEmpty else { return nil }
        let sign: Double = direction == .forward ? 1 : -1
        let session = session
        if let binding = session.customBinding?(event) {
            guard let step = session.relativeSeekStep(of: binding), step * sign > 0 else { return nil }
            let fallback = prefs.seekStepShort
            return {
                if session.controller.state(of: binding).isEnabled { session.perform(binding) } else { session.seekRelative(sign * fallback) }
            }
        }
        guard !builtInKeysOff() else { return nil }
        let step = prefs.seekStepShort
        return { session.seekRelative(sign * step) }
    }

    // MARK: - Acting

    @discardableResult
    private func apply(_ action: FlayerHoldSeekMachine.Action) -> Bool {
        switch action {
        case .passThrough:
            syncTimers()
            return false
        case .swallow:
            syncTimers()
            return true
        case .tapSeek:
            let run = tap
            tap = nil
            syncTimers()
            session.ui.noteActivity()
            run?()
            return true
        case .beginHold(let direction):
            syncTimers()
            // No noteActivity here: the transport bar stays as it is, so the picture stays clear while it speeds up
            // (the pill and the progress show the hold).
            switch session.beginHoldPlayback(direction, explainNotPlaying: false) {
            case .started:
                hasStartedHold = true
            case .refused(.notPlaying):
                // Paused or nothing open: the held arrow steps (or says why it cannot) instead of doing nothing.
                steppingTap = tap
                steppingTap?()
            case .refused:
                break
            }
            syncTimers()
            return true
        case .endHold:
            finishHold()
            syncTimers()
            return true
        }
    }

    private func finishHold() {
        steppingTap = nil
        guard hasStartedHold else { return }
        hasStartedHold = false
        session.endHoldPlayback()
    }

    /// One delay timer while a key is pending, one watchdog while a hold runs, none otherwise.
    private func syncTimers() {
        switch machine.phase {
        case .idle:
            cancelDelay(); cancelWatchdog(); tap = nil; steppingTap = nil
        case .pending(_, let since):
            cancelWatchdog()
            if delayStart != since {
                cancelDelay()
                delayStart = since
                let remaining = max(0, FlayerHoldSeekMachine.holdDelay - (environment.now() - since))
                delayCancel = environment.schedule(remaining, false) { [weak self] in self?.delayFired() }
            }
        case .holding:
            cancelDelay()
            if watchdogCancel == nil {
                watchdogCancel = environment.schedule(Self.watchdogInterval, true) { [weak self] in self?.watchdogFired() }
            }
        }
    }

    private func cancelDelay() { delayCancel?(); delayCancel = nil; delayStart = nil }
    private func cancelWatchdog() { watchdogCancel?(); watchdogCancel = nil }

    private func delayFired() {
        delayCancel = nil
        delayStart = nil
        // The switch may have been turned off while the delay ran (nothing observable changed, so nothing re-ran the check).
        preferencesChanged()
        guard let key = machine.trackedKey, machine.isPending else { return }
        if keyStateTrusted, !environment.isKeyDown(key) {
            apply(machine.cancel(.missedKeyUp))
            return
        }
        apply(machine.tick(at: environment.now()))
    }

    private func watchdogFired() {
        preferencesChanged()
        guard let key = machine.trackedKey, machine.isHolding else { return }
        if keyStateTrusted, !environment.isKeyDown(key) { apply(machine.cancel(.missedKeyUp)) }
    }
}
