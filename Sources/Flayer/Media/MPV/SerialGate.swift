import Foundation

/// A first-in-first-out lock for async work on the main actor. The writers of the `af` property hold it
/// from composing the value to writing it, so each one composes from the newest state of every producer
/// and no write is ordered after one that was composed later.
@MainActor
final class SerialGate {
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run<T>(_ body: () async throws -> T) async rethrows -> T {
        if held { await withCheckedContinuation { waiters.append($0) } } else { held = true }
        defer {
            if waiters.isEmpty { held = false } else { waiters.removeFirst().resume() }
        }
        return try await body()
    }
}
