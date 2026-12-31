import Foundation

/// What the first film would otherwise pay for is made ready once, when the window has been on screen and left alone for a second. Not in
/// a launch that brings a film (the film needs it at once and makes it itself), and not while nobody sees the window: hidden, closed or
/// in the background it is put off until the window is used again.
@MainActor
final class RoomPreparation {
    struct State: Equatable {
        /// The window can be seen and the application is the active one.
        var isUsed = false
        var hasMedia = false
        var isMoving = false
        /// Seconds since the last key or mouse event.
        var quiet: TimeInterval = 0
    }

    enum Step: Equatable { case prepare, wait(TimeInterval), putOff, never }

    static let quiet: TimeInterval = 1

    static func step(_ state: State, launchBringsFilm: Bool) -> Step {
        if launchBringsFilm || state.hasMedia { return .never }
        guard state.isUsed else { return .putOff }
        if state.isMoving { return .wait(quiet) }
        return state.quiet >= quiet ? .prepare : .wait(quiet - state.quiet)
    }

    private let state: () -> State
    private let launchBringsFilm: () -> Bool
    private let sleep: (TimeInterval) async throws -> Void
    private let prepare: () -> Void
    private var task: Task<Void, Never>?
    private(set) var isOver = false
    /// The film of the launch has been and gone.
    private var isRenewed = false

    init(state: @escaping () -> State, launchBringsFilm: @escaping () -> Bool, sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         prepare: @escaping () -> Void) {
        self.state = state; self.launchBringsFilm = launchBringsFilm; self.sleep = sleep; self.prepare = prepare
    }

    /// The window came on screen or the application became active: the second begins.
    func consider() {
        guard !isOver, task == nil else { return }
        task = Task { [weak self] in
            defer { self?.task = nil }
            var wait = Self.quiet
            while let self {
                do { try await self.sleep(wait) } catch { return }
                guard !Task.isCancelled else { return }
                switch Self.step(self.state(), launchBringsFilm: !self.isRenewed && self.launchBringsFilm()) {
                case .prepare: self.isOver = true; self.prepare(); return
                case .wait(let more): wait = max(more, 0.05)
                case .putOff: return
                case .never: self.isOver = true; return
                }
            }
        }
    }

    /// A film has been closed and what it used was taken down: the next one finds it ready as well.
    func renew() { isOver = false; isRenewed = true; consider() }

    /// The window was closed or hidden, or the application went to the background.
    func putOff() { task?.cancel(); task = nil }
}
