import Foundation
import os

/// Waits for work with a deadline that really bounds the test: the work runs in an unstructured task and
/// is never awaited after the deadline (a task group would wait for a stuck child and end at the suite's
/// time limit instead of failing by its assertion).
enum BoundedWait {
    /// Returns the work's result, rethrows its error, or returns nil once `seconds` have passed.
    /// On expiry the task is cancelled and the caller must release whatever the work is blocked on.
    static func run<T: Sendable>(seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T? {
        let box = OSAllocatedUnfairLock<Result<T, Error>?>(initialState: nil)
        let task = Task {
            let result: Result<T, Error>
            do { result = .success(try await work()) } catch { result = .failure(error) }
            box.withLock { $0 = result }
        }
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if let result = box.withLock({ $0 }) { return try result.get() }
            try? await Task.sleep(for: .milliseconds(5))
        }
        if let result = box.withLock({ $0 }) { return try result.get() }
        task.cancel()
        return nil
    }
}
