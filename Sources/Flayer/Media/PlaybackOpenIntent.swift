import os

extension FlayerPhase {
    func wantsPauseControl(userWantsPlayback: Bool) -> Bool {
        switch self {
        case .playing, .buffering: return true
        case .opening, .loading: return userWantsPlayback
        case .idle, .paused, .ended, .failed: return false
        }
    }

    /// Playback is under way: playing, or a short buffering stall. An open, a load or a pause is not.
    var isRunning: Bool {
        switch self {
        case .playing, .buffering: return true
        case .opening, .loading, .idle, .paused, .ended, .failed: return false
        }
    }
}

/// Shared with the engine so the native load can read the latest user intent at startup.
/// Its identity also keeps a late update scoped to the load that received it.
final class PlaybackOpenIntent: Sendable {
    private let value: OSAllocatedUnfairLock<Bool>

    init(autoplay: Bool) { value = OSAllocatedUnfairLock(initialState: autoplay) }

    var wantsPlayback: Bool { value.withLock { $0 } }

    func update(_ wantsPlayback: Bool) { value.withLock { $0 = wantsPlayback } }
}
