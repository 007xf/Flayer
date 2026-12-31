import Foundation
import os

/// A real stop owns a single housekeeping turn. Queueing reserves the epoch;
/// claiming under CGL spends the stop's debt. A speculative open can invalidate a
/// queued epoch without losing (or paying twice) the underlying debt.
final class MPVIdleVideoRelease: Sendable {
    enum Point: Hashable, Sendable { case queued, beforeLock, insideLock, skipped, nativeFailure, discarded, newFile, retired, forced }
    typealias Observer = @Sendable (Point) -> Void
    struct Ticket: Sendable { let epoch: UInt64; let observe: Observer? }
    private struct State: Sendable {
        var epoch: UInt64 = 0, queued: UInt64?
        var retired = false, opening = false, ownsStop = false, claimed = false
        var observe: Observer?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func observe(_ handler: Observer?) { state.withLock { $0.observe = handler } }
    func newStop() {
        state.withLock { s in
            guard !s.retired else { return }
            s.epoch &+= 1; s.opening = false; s.ownsStop = true; s.claimed = false; s.queued = nil
        }
    }
    var needsEvidence: Bool {
        state.withLock { !$0.retired && $0.ownsStop && ($0.opening || (!$0.claimed && $0.queued != $0.epoch)) }
    }
    var opening: Bool { state.withLock { $0.opening } }
    func resumeOwedIdle() {
        state.withLock { s in
            guard !s.retired, s.ownsStop, s.opening else { return }
            s.epoch &+= 1; s.opening = false // A previously claimed turn remains spent.
        }
    }
    func ticket() -> Ticket? {
        state.withLock { s in
            guard !s.retired, !s.opening, s.ownsStop, !s.claimed, s.queued != s.epoch else { return nil }
            s.queued = s.epoch
            return Ticket(epoch: s.epoch, observe: s.observe)
        }
    }
    func claim(_ ticket: Ticket) -> Bool {
        state.withLock { s in
            guard !s.retired, !s.opening, s.ownsStop, !s.claimed, s.epoch == ticket.epoch else { return false }
            s.claimed = true; return true
        }
    }
    func replaced(_ ticket: Ticket) -> Bool {
        state.withLock { !$0.retired && $0.opening && $0.epoch != ticket.epoch }
    }
    // Never call mpv or acquire CGL/callback locks under this leaf lock.
    func invalidate(closing: Bool = false) {
        let notify = state.withLock { s -> Observer? in
            guard !s.retired else { return nil }
            s.epoch &+= 1; s.retired = closing; s.opening = !closing
            return s.observe
        }
        notify?(closing ? .retired : .newFile)
    }
}
