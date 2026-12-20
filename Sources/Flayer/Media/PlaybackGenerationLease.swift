import Foundation

/// One acquisition belongs to exactly one generation. Readers never see retired resources;
/// concurrent cleanup paths await the same release, without holding the lock across an await.
final class PlaybackGenerationLease<Resource: Sendable>: @unchecked Sendable {
    private enum State {
        case active(Resource)
        case releasing(Task<Void, Never>)
    }

    let generation: UInt64
    private let lock = NSLock()
    private var state: State
    private let release: @Sendable (Resource) async -> Void

    init(generation: UInt64, resource: Resource, release: @escaping @Sendable (Resource) async -> Void) {
        self.generation = generation
        self.state = .active(resource)
        self.release = release
    }

    func resource(for current: UInt64) -> Resource? {
        lock.withLock {
            guard generation == current, case .active(let resource) = state else { return nil }
            return resource
        }
    }

    private func beginRelease() -> Task<Void, Never> {
        lock.withLock {
            switch state {
            case .releasing(let task): return task
            case .active(let resource):
                let task = Task { [release] in await release(resource) }
                state = .releasing(task)
                return task
            }
        }
    }

    func invalidate() async { await beginRelease().value }
    deinit { _ = beginRelease() }
}
