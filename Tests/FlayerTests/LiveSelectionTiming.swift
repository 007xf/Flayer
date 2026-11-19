import Foundation
@testable import Flayer

/// Notes when the first probe answered, to measure how long the selector took to return after that.
final class ProbeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var first: TimeInterval?
    func note() {
        lock.lock(); defer { lock.unlock() }
        if first == nil { first = ProcessInfo.processInfo.systemUptime }
    }
    /// Seconds from the first answer to now, or nil when no probe has answered.
    func lag() -> TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        return first.map { ProcessInfo.processInfo.systemUptime - $0 }
    }
}

/// The wall-clock bound of the "does not wait for a slow line" tests.
///
/// The requirement is that the selector returns as soon as the first line answers instead of waiting for the
/// slow ones (which here take two seconds). The tests keep the 0.3 s bound, but measure the time the selector
/// itself needs after the fast line answered, not the time since the call started: that total also contains the
/// time a busy machine takes to start the probe tasks and to wake the fast probe's timer, which is not the
/// selector's and which exceeded 0.3 s whenever other test suites occupied the thread pool. How long a busy
/// machine takes to hand control back is measured in the same run, with the same candidates and every probe
/// equally fast, and added to the allowance. A scenario is run up to three times and its best lag counts: a
/// stall of the whole process hits one run, while a selector that waits for the slow line is late in every run.
enum LiveSelectionTiming {
    static let bound = 0.3
    static let fastProbe: TimeInterval = 0.02

    /// Seconds the selector takes to return after the first of equally fast probes answered; the worst of `rounds`.
    static func returnLag(_ candidates: [LiveStreamCandidate], rounds: Int = 3) async throws -> TimeInterval {
        var worst = 0.0
        for _ in 0..<rounds {
            let clock = ProbeClock()
            let selector = LiveStreamSelector { _, _ in
                try await Task.sleep(nanoseconds: UInt64(fastProbe * 1_000_000_000))
                clock.note()
                return 4096
            }
            _ = try await selector.select(candidates, session: LiveHTTPSession(), platformID: "calibration")
            worst = max(worst, clock.lag() ?? 0)
        }
        return worst
    }

    /// Runs `run` (one selection, returning its lag and checking its own result) until its lag is within the
    /// bound or `attempts` is used up; returns the best lag and the allowance for this run's conditions.
    static func measure(_ candidates: [LiveStreamCandidate], attempts: Int = 3,
                        _ run: () async throws -> TimeInterval) async throws -> (lag: TimeInterval, allowance: TimeInterval) {
        var best = TimeInterval.infinity
        for _ in 0..<attempts {
            best = min(best, try await run())
            if best < bound { break }
        }
        return (best, bound + (try await returnLag(candidates)))
    }
}
