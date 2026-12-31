import Foundation
import os

/// Makes the mpv engine off the main thread and keeps it until a film adopts it.
///
/// Owned by the coordinator, which publishes an engine only when a film adopts it. At most one
/// engine exists here at a time: the next one is built only after the one before it has closed.
/// An open waits for a change of state and never for the native calls themselves, so cancelling
/// it takes effect while libmpv is still loading.
@MainActor
final class MPVEnginePreparation {
    /// One interval per part, each with a fixed name and no values, for measuring in a real window.
    nonisolated static let signposter = OSSignposter(subsystem: "app.flayer", category: "engine-ready")

    /// What a running engine can still take before its first film. Every other setting is fixed when it is created.
    struct LiveSettings: Equatable {
        var volume: Double
        var muted: Bool
        var hwdec: String
    }

    enum Step { case empty, building, ready, reconciling, retiring }

    private enum State {
        case empty
        case building(attempt: UInt64, engine: Task<MPVBackend, Error>, onDemand: Bool)
        case ready(MPVBackend, applied: LiveSettings)
        case reconciling(MPVBackend)
        case retiring(Task<Void, Never>)
    }

    private var state = State.empty { didSet { didChangeStep?(step) } }
    private var attempt: UInt64 = 0
    /// Asked for while an engine was still closing.
    private var preparesNext: MPVBackendConfiguration?
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private let worker = DispatchQueue(label: "app.flayer.mpv.create", qos: .userInitiated)

    /// Tests wrap the real initializer to count, hold or redirect it.
    var makeBackend: @Sendable (MPVBackendConfiguration) throws -> MPVBackend = { try MPVBackend(configuration: $0) }
    /// Tests only.
    var didChangeStep: ((Step) -> Void)?
    var didChangeWaiters: ((Int) -> Void)?

    var step: Step {
        switch state {
        case .empty: return .empty
        case .building: return .building
        case .ready: return .ready
        case .reconciling: return .reconciling
        case .retiring: return .retiring
        }
    }

    deinit {
        // A build still running closes its own result (see `build`).
        if case .ready(let core, _) = state { Task { await core.close() } }
    }

    func prepare(_ configuration: MPVBackendConfiguration) {
        switch state {
        case .empty: build(configuration, onDemand: false)
        case .retiring: preparesNext = configuration
        case .building, .ready, .reconciling: break
        }
    }

    /// Hands over the one engine, built now if there is none, with the settings wanted at that moment.
    /// `adopt` runs in the same main-actor turn as the last comparison; when it throws, the engine stays here.
    func claim(wanted: () -> (configuration: MPVBackendConfiguration, live: LiveSettings),
               adopt: (MPVBackend) throws -> Void) async throws {
        var writes = 0, writeHasFailed = false
        while true {
            try Task.checkCancellation()
            guard case .ready(let core, let applied) = state else {
                if case .empty = state { build(wanted().configuration, onDemand: true) }
                try await stateChange()
                continue
            }
            let (configuration, live) = wanted()
            if !Self.fits(core.configuration, configuration) || (live != applied && writes == 2) {
                writes = 0
                retire { core }
                continue
            }
            if live == applied {
                state = .empty
                do { try adopt(core) } catch { state = .ready(core, applied: applied); throw error }
                return
            }
            writes += 1
            state = .reconciling(core)
            var failure: Error?
            do { try await core.applyFirstOpenSettings(live) } catch { failure = error }
            // Closing the coordinator can have retired it during the hop.
            guard case .reconciling(let current) = state, current === core else { continue }
            if let failure {
                retire { core }
                if writeHasFailed { throw failure }
                writeHasFailed = true; writes = 0
            } else {
                state = .ready(core, applied: live)
                wake()
            }
        }
    }

    /// Gives up an engine that no film has adopted, including one that is still being built.
    func discard() {
        preparesNext = nil
        switch state {
        case .empty, .retiring: break
        case .building(_, let engine, _): retire { try? await engine.value }
        case .ready(let core, _), .reconciling(let core): retire { core }
        }
    }

    func waitUntilRetired() async {
        if case .retiring(let closing) = state { await closing.value }
    }

    private func build(_ configuration: MPVBackendConfiguration, onDemand: Bool) {
        attempt &+= 1
        let id = attempt, worker = worker, make = makeBackend
        let engine = Task {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MPVBackend, Error>) in
                worker.async {
                    continuation.resume(with: Result {
                        try Self.signposter.withIntervalSignpost("EngineNativeCreate") { try make(configuration) }
                    })
                }
            }
        }
        state = .building(attempt: id, engine: engine, onDemand: onDemand)
        Task { [weak self] in
            let result = await engine.result
            guard let self else {
                if case .success(let core) = result { await core.close() }
                return
            }
            self.finishBuild(id, result)
        }
    }

    private func finishBuild(_ id: UInt64, _ result: Result<MPVBackend, Error>) {
        // An attempt that was given up is closed by its retirement.
        guard case .building(id, _, let onDemand) = state else { return }
        switch result {
        case .success(let core):
            state = .ready(core, applied: LiveSettings(core.configuration))
            wake()
        case .failure(let error):
            state = .empty
            // Nobody asked for a failed preparation: an open that joined it makes its own attempt.
            wake(throwing: onDemand ? error : nil)
        }
    }

    private func retire(_ engine: @escaping @Sendable () async -> MPVBackend?) {
        state = .retiring(Task { [weak self] in
            await engine()?.close()
            guard let self else { return }
            self.state = .empty
            if let next = self.preparesNext { self.preparesNext = nil; self.build(next, onDemand: false) }
            self.wake()
        })
    }

    private func stateChange() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // A cancellation from here on reaches the main actor after the registration.
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                waiters[id] = continuation
                didChangeWaiters?(waiters.count)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
    }

    private func wake(throwing error: Error? = nil) {
        let waiting = waiters.values
        waiters = [:]
        for waiter in waiting {
            if let error { waiter.resume(throwing: error) } else { waiter.resume() }
        }
    }

    /// Compares what was asked for: a refused float framebuffer must not make a new engine at every open.
    private static func fits(_ made: MPVBackendConfiguration, _ wanted: MPVBackendConfiguration) -> Bool {
        made.renderMode == wanted.renderMode && made.audioEnabled == wanted.audioEnabled
            && made.floatFramebuffer == wanted.floatFramebuffer && made.videoQuality == wanted.videoQuality
            && MPVBackend.logDestination(made) == MPVBackend.logDestination(wanted)
    }
}

extension MPVEnginePreparation.LiveSettings {
    init(_ configuration: MPVBackendConfiguration) {
        self.init(volume: configuration.initialVolume, muted: configuration.initiallyMuted,
                  hwdec: MPVDecoderPolicy.hwdec(enabled: configuration.hardwareDecoding, renderMode: configuration.renderMode,
                                                needsSoftwareFrames: false))
    }
}
