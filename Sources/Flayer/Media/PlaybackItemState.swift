import Observation

/// The current open, including the interval before either engine publishes media.
@MainActor @Observable
public final class PlaybackItemState {
    public enum Stage: Equatable, Sendable { case none, resolving, loading, ready, failed }
    public enum Kind: Equatable, Sendable { case localFile, driveFile, directURL, webPage, mediaServer, live }

    public struct Snapshot: Equatable, Sendable {
        public let generation: UInt64
        public let stage: Stage
        public let title: String?
        public let kind: Kind?
        public var identity: UInt64? { stage == .none ? nil : generation }
        public var isLive: Bool { kind == .live }
    }

    public private(set) var snapshot = Snapshot(generation: 0, stage: .none, title: nil, kind: nil)
    public var generation: UInt64 { snapshot.generation }
    public var stage: Stage { snapshot.stage }
    public var identity: UInt64? { snapshot.identity }
    public var title: String? { snapshot.title }
    public var kind: Kind? { snapshot.kind }
    public var isLive: Bool { snapshot.isLive }

    func begin(generation: UInt64) {
        snapshot = Snapshot(generation: generation, stage: .resolving, title: nil, kind: nil)
    }

    func known(title: String, kind: Kind?) {
        snapshot = Snapshot(generation: generation, stage: .loading, title: title, kind: kind)
    }

    func setStage(_ stage: Stage) {
        snapshot = Snapshot(generation: generation, stage: stage, title: title, kind: kind)
    }

    func clear(generation: UInt64) {
        snapshot = Snapshot(generation: generation, stage: .none, title: nil, kind: nil)
    }
}
