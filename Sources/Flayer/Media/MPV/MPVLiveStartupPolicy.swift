import Foundation

/// Applies only to a confirmed live source. Restores the actual original client
/// options before a later VOD/local load; it never changes quality selection.
@MainActor public final class MPVLiveStartupPolicy {
    private let namespace = UUID().uuidString
    private var revision: UInt64 = 0
    private var fence: MPVPropertyTransactionFence?
    private var storedCore: MPVBackend?
    private var overriding = false
    private var defaults: [MPVPropertyMutation] = []
    private let names = ["cache-pause-initial", "cache-pause-wait", "demuxer-lavf-analyzeduration"]
    public init() {}
    public func cancel() { fence?.cancel(); revision &+= 1 }
    public func clear() { cancel(); storedCore = nil; defaults = []; overriding = false }
    public func configure(live: Bool, core: MPVBackend) async throws {
        cancel()
        let currentRevision = revision
        if storedCore !== core { storedCore = core; defaults = []; overriding = false }
        guard live || overriding else { return }
        let previouslyOverriding = overriding
        let fence = MPVPropertyTransactionFence(); self.fence = fence
        let snapshot = try await core.propertySnapshot(names)
        try Task.checkCancellation()
        guard revision == currentRevision, !fence.isCancelled else { throw CancellationError() }
        if live && !overriding {
            var saved: [MPVPropertyMutation] = []
            for name in names {
                switch snapshot.values[name] ?? .null {
                case .flag(let flag): saved.append(.flag(name, flag))
                case .number(let number): saved.append(.number(name, number))
                case .string(let string): saved.append(.string(name, string))
                default: throw MPVBackendError.operation(FL("无法保存直播起播参数的原始值"))
                }
            }
            defaults = saved; overriding = true
        }
        let changes: [MPVPropertyMutation] = live
            ? [.flag("cache-pause-initial", false), .number("cache-pause-wait", 0.2), .number("demuxer-lavf-analyzeduration", 0.2)] : defaults
        do {
            _ = try await core.applyPropertyTransaction(changes, expectedGeneration: snapshot.generation,
                namespace: namespace, domain: "live-startup", revision: currentRevision, fence: fence)
            try Task.checkCancellation()
            guard revision == currentRevision else { throw CancellationError() }
            if !live { overriding = false; defaults = [] }
        } catch {
            if revision == currentRevision, !previouslyOverriding { overriding = false; defaults = [] }
            throw error
        }
    }
}
