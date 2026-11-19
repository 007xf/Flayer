import Foundation
import Observation

enum FlayerObservation {
    /// Waits until something `read` touches changes, or the task is cancelled. Unlike a bare
    /// `withObservationTracking` continuation, a cancelled waiter returns at once, so a
    /// loop built on it ends with its owner.
    @MainActor static func nextChange(_ read: @escaping @MainActor () -> Void) async {
        let once = ResumeOnce()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                once.install(continuation)
                withObservationTracking(read) { once.resume() }
            }
        } onCancel: {
            once.resume()
        }
    }

    /// Resumes its continuation exactly once, whichever of change or cancellation comes first.
    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var resumed = false

        func install(_ continuation: CheckedContinuation<Void, Never>) {
            lock.lock()
            if resumed { lock.unlock(); continuation.resume(); return }
            self.continuation = continuation
            lock.unlock()
        }

        func resume() {
            lock.lock()
            resumed = true
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume()
        }
    }
}
