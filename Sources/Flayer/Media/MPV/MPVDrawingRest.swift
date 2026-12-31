import Foundation
import Dispatch
import os

/// FIFO of the main thread's geometry transactions for one renderer. The owner
/// of a pending transaction is this coordinator (and its queued blocks), not
/// the view or renderer: releasing either must not strand a caller's continuation.
final class MPVDrawingRest: Sendable {
    typealias Work = @MainActor (_ done: @escaping () -> Void) -> Void
    typealias MainDispatch = @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void

    static let dispatchOnMain: MainDispatch = { action in
        DispatchQueue.main.async { action() }
    }

    /// One attempt is registered only for the duration of its display-queue
    /// turn. All ways to open the gate (done, return, timeout, stop) are idempotent.
    private final class Attempt: Sendable {
        private enum Phase: Sendable {
            case queued, waiting(UInt64), running, over
        }
        private let phase = OSAllocatedUnfairLock(initialState: Phase.queued)
        private let over = DispatchSemaphore(value: 0)

        func prepare(deadline: DispatchTime) {
            phase.withLock {
                if case .queued = $0 { $0 = .waiting(deadline.uptimeNanoseconds) }
            }
        }

        func begin() -> Bool {
            phase.withLock {
                guard case .waiting(let deadline) = $0,
                      DispatchTime.now().uptimeNanoseconds < deadline else { return false }
                $0 = .running
                return true
            }
        }

        func end() {
            phase.withLock {
                if case .over = $0 { return }
                $0 = .over
                // Publish and signal indivisibly to another end caller; in
                // particular stop cannot observe "over" before the signal.
                over.signal()
            }
        }

        func wait(until deadline: DispatchTime) -> Bool {
            let expired = over.wait(timeout: deadline) == .timedOut
            if expired { end() }
            return expired
        }
    }

    // Both locks are leaves. No other lock, queue hop, caller code, or wait
    // is entered while either is held; end only signals a semaphore. Only
    // the display queue waits on it. The main actor owns the FIFO and work.
    private struct Shared: Sendable {
        var stopped = false
        var active: Attempt?
    }
    private let state = OSAllocatedUnfairLock(initialState: Shared())
    private var stopped: Bool { state.withLock { $0.stopped } }

    private struct Job {
        let queue: DispatchQueue
        let canDraw: Bool
        let limit: DispatchTimeInterval
        let dispatch: MainDispatch
        let waitEnded: (@Sendable (Bool) -> Void)?
        let work: Work
        var attempts = 0
    }
    @MainActor private var pending: [Job] = []
    @MainActor private var current: Attempt?
    @MainActor private var executing = false

    @MainActor
    func enqueue(on queue: DispatchQueue, canDraw: Bool, limit: DispatchTimeInterval,
                 dispatch: @escaping MainDispatch, waitEnded: (@Sendable (Bool) -> Void)?,
                 work: @escaping Work) {
        pending.append(Job(queue: queue, canDraw: canDraw, limit: limit, dispatch: dispatch,
                           waitEnded: waitEnded, work: work))
        pump()
    }

    /// Called without callbackLock, after retiring the layer and before the
    /// renderer's synchronous queue drain. Signal directly; do not wait for
    /// the main actor (the caller may itself be in work on that actor).
    func stop() {
        let (first, attempt) = state.withLock {
            let first = !$0.stopped
            $0.stopped = true
            return (first, $0.active)
        }
        attempt?.end()
        if first {
            DispatchQueue.main.async { self.drainStopped() }
        }
    }

    @MainActor
    private func drainStopped() {
        // Invalidate queued/late main callbacks first. Pop before invoking so
        // reentrant stopped calls respect call order and cannot invoke twice.
        current = nil
        while !pending.isEmpty {
            let job = pending.removeFirst()
            job.work({})
        }
    }

    @MainActor
    private func pump() {
        if stopped { drainStopped(); return }
        guard current == nil, !executing else { return }
        while let job = pending.first {
            if !job.canDraw {
                pending.removeFirst()
                executing = true
                job.work({})
                executing = false
                if stopped { drainStopped(); return }
                continue
            }
            let attempt = Attempt()
            pending[0].attempts += 1
            current = attempt
            // Capture neither renderer/layer/view nor the caller's work in
            // the display block. The coordinator owns the work until delivery.
            let queue = job.queue, limit = job.limit, dispatch = job.dispatch, waitEnded = job.waitEnded
            queue.async {
                let now = DispatchTime.now()
                let deadline = min(now + limit, now + .milliseconds(100))
                attempt.prepare(deadline: deadline)
                let registered = self.state.withLock {
                    guard !$0.stopped else { return false }
                    $0.active = attempt
                    return true
                }
                guard registered else { return }
                dispatch { self.deliver(attempt) }
                // A bounded gate, as in the original window helper. A main
                // transaction itself must be brief: the deadline also opens
                // the gate if running work outlasts it, but never reruns work.
                let expired = attempt.wait(until: deadline)
                self.state.withLock { if $0.active === attempt { $0.active = nil } }
                waitEnded?(expired)
            }
            return
        }
    }

    @MainActor
    private func deliver(_ attempt: Attempt) {
        guard current === attempt else { return }
        current = nil
        if stopped { drainStopped(); return }
        let beganOnTime = attempt.begin()
        if !beganOnTime, pending[0].attempts < 3 {
            // Leave this job at the head even through its retries. Later
            // requests cannot cut ahead of it or cancel a transaction.
            pump()
            return
        }
        let job = pending.removeFirst()
        executing = true
        // On the third late arrival, deliver even without a live gate.
        job.work { attempt.end() }
        attempt.end()
        executing = false
        pump()
    }
}

extension MPVVideoView {
    /// Give a short, synchronous main-thread geometry change an opportunity
    /// to run without the renderer flushing a partially updated CA tree.
    /// Call done early if drawing may resume before work returns (e.g. close).
    @MainActor
    public func whileDrawingRests(_ work: @escaping @MainActor (_ done: @escaping () -> Void) -> Void) {
        videoLayer.whileDrawingRests(work)
    }
}
