import Foundation

/// Tap versus hold on the bare ← and → keys.
///
/// A tap (released before `holdDelay`) seeks by the normal step when the key comes up. Holding past `holdDelay` starts
/// a temporary 2× play (→) or rewind (←) that ends when the key comes up. The machine is pure: it owns no timer and
/// no clock. The window controller feeds it the key events with their time, asks it again (`tick`) when its own timer
/// fires, and carries out the action it returns.
///
/// While a key is pending or holding, every repeat of it is swallowed (holding no longer seeks by steps), any other
/// key cancels the hold without a tap, and the cancelled key stays ignored until it comes up.
struct FlayerHoldSeekMachine: Equatable {
    /// Seconds a key must stay down before the hold begins.
    static let holdDelay: Double = 0.35
    /// Timers fire a hair early or late against the clock the press was stamped with; this much counts as on time.
    static let tolerance: Double = 1e-6
    static let leftArrow: UInt16 = 123
    static let rightArrow: UInt16 = 124

    static func direction(of keyCode: UInt16) -> FlayerHoldDirection? {
        switch keyCode {
        case leftArrow: .backward
        case rightArrow: .forward
        default: nil
        }
    }

    enum Phase: Equatable {
        case idle
        /// Down, not yet a tap or a hold.
        case pending(keyCode: UInt16, since: Double)
        case holding(keyCode: UInt16)
    }

    /// What the caller does with the event it just passed in.
    enum Action: Equatable {
        /// The machine does not own the event: handle it as before.
        case passThrough
        /// The machine consumed the event and nothing else happens.
        case swallow
        /// Released in time: seek by the normal step in this direction.
        case tapSeek(FlayerHoldDirection)
        case beginHold(FlayerHoldDirection)
        /// The hold is over (release, cancel): end the temporary playback. Also consumes the event.
        case endHold
    }

    enum CancelReason: Equatable {
        /// The window or the app stopped receiving key events, so key-ups that are still to come are lost.
        case focusLost
        /// Something else took over while the key may still be down (an overlay, another media).
        case interrupted
        /// The physical key is no longer down although no key-up arrived.
        case missedKeyUp
        /// 长按 → / ← 变速播放 was switched off: the machine is cleared and nothing stays ignored.
        case disabled
    }

    private(set) var phase: Phase = .idle
    /// Keys whose repeats and key-up are swallowed because their press was cancelled.
    private(set) var ignored: Set<UInt16> = []

    var isHolding: Bool { if case .holding = phase { return true } else { return false } }
    var isPending: Bool { if case .pending = phase { return true } else { return false } }
    var isActive: Bool { phase != .idle }
    /// The arrow whose press the machine is tracking.
    var trackedKey: UInt16? {
        switch phase {
        case .idle: nil
        case .pending(let key, _), .holding(let key): key
        }
    }

    /// A key-down of ← or →. `eligible` is the caller's verdict that the key is a bare arrow the player owns
    /// (not a focused control, an overlay or a text field; no chord; the binding is the seek step). An arrow whose
    /// press was cancelled stays swallowed whatever `eligible` says.
    mutating func keyDown(_ keyCode: UInt16, isRepeat: Bool, eligible: Bool, at time: Double) -> Action {
        guard let direction = Self.direction(of: keyCode) else { return .passThrough }
        if ignored.contains(keyCode) {
            // Repeats of a cancelled press stay swallowed; a fresh press cannot be its continuation, so its lost key-up must not kill it.
            if isRepeat { return .swallow }
            ignored.remove(keyCode)
        }
        switch phase {
        case .idle:
            guard eligible else { return .passThrough }
            // A repeat with no press behind it: its press was handled before the machine was reset.
            if isRepeat { ignored.insert(keyCode); return .swallow }
            phase = .pending(keyCode: keyCode, since: time)
            return .swallow
        case .pending(let key, let since):
            if key == keyCode {
                guard eligible else { return cancelAndLeaveToNormalPath() }
                if isRepeat {
                    guard time - since >= Self.holdDelay - Self.tolerance else { return .swallow }
                    phase = .holding(keyCode: key)
                    return .beginHold(direction)
                }
                // A second press without a release: the key-up was lost. Start over.
                phase = .pending(keyCode: keyCode, since: time)
                return .swallow
            }
            return switchKey(to: keyCode, eligible: eligible, at: time)
        case .holding(let key):
            if key == keyCode {
                guard eligible else { return cancelAndLeaveToNormalPath() }
                if isRepeat { return .swallow }
                // The key-up was lost: end the hold; the press starts a new pending one.
                phase = .pending(keyCode: keyCode, since: time)
                return .endHold
            }
            return switchKey(to: keyCode, eligible: eligible, at: time)
        }
    }

    /// A key-up. Returns `.passThrough` for keys the machine never owned.
    mutating func keyUp(_ keyCode: UInt16, at time: Double) -> Action {
        guard Self.direction(of: keyCode) != nil else { return .passThrough }
        if ignored.remove(keyCode) != nil { return .swallow }
        switch phase {
        case .pending(let key, _) where key == keyCode:
            // A release that outran a late timer still counts as a tap, so a press is never silent.
            phase = .idle
            return .tapSeek(Self.direction(of: key)!)
        case .holding(let key) where key == keyCode:
            phase = .idle
            return .endHold
        default:
            return .passThrough
        }
    }

    /// The caller's timer fired: begins the hold when the key has been down long enough.
    mutating func tick(at time: Double) -> Action {
        guard case .pending(let key, let since) = phase, time - since >= Self.holdDelay - Self.tolerance,
              let direction = Self.direction(of: key) else { return .swallow }
        phase = .holding(keyCode: key)
        return .beginHold(direction)
    }

    /// Any key other than ← and → went down: it ends a hold and drops a pending press without a tap.
    mutating func otherKeyDown() -> Action { cancelTracked() }

    /// Outside circumstances cancelled the press. Returns `.endHold` when a hold was running.
    @discardableResult
    mutating func cancel(_ reason: CancelReason) -> Action {
        let wasHolding = isHolding
        switch reason {
        case .focusLost, .disabled: phase = .idle; ignored.removeAll()
        case .missedKeyUp:
            // The key is up although no key-up came: a press still pending was a tap and is delivered, not dropped.
            if case .pending(let key, _) = phase, let direction = Self.direction(of: key) {
                phase = .idle
                return .tapSeek(direction)
            }
            phase = .idle
        case .interrupted: _ = cancelTracked()
        }
        return wasHolding ? .endHold : .swallow
    }

    private mutating func cancelTracked() -> Action {
        let wasHolding = isHolding
        if let key = trackedKey { ignored.insert(key) }
        phase = .idle
        return wasHolding ? .endHold : .swallow
    }

    /// The tracked key came back as something the machine does not own (a modifier joined it): the press is dropped, a running
    /// hold ends, and an event that ended nothing goes on to the normal key path.
    private mutating func cancelAndLeaveToNormalPath() -> Action {
        cancelTracked() == .endHold ? .endHold : .passThrough
    }

    private mutating func switchKey(to keyCode: UInt16, eligible: Bool, at time: Double) -> Action {
        let ended = cancelTracked()
        guard eligible else { return ended == .endHold ? .endHold : .passThrough }
        if ended == .endHold {
            // The new arrow's press starts fresh; the controller ends the old hold first.
            phase = .pending(keyCode: keyCode, since: time)
            return .endHold
        }
        phase = .pending(keyCode: keyCode, since: time)
        return .swallow
    }
}
