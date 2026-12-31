import Foundation

/// The 网盘资源 shares the user handed to the cloud-drive app in this run (memory only, never written to disk). The home screen and the
/// 影视 detail read it to tell the user what is waiting for confirmation. It keeps the title and whether a code existed, never the link
/// or the code. This manual path saves nothing; a save through QuarkFS is `VodPanSouSaveCenter`.
@MainActor @Observable final class PanSouHandoffLog {
    struct Entry: Identifiable, Equatable {
        /// The id of the `HandoffRequest`.
        let id: UUID
        /// The title of the result row, for display only.
        let title: String
        let hasExtractionCode: Bool
        let submittedAt: Date
        var phase: Phase
        /// Candidates the user answered 不是 to on the home screen.
        var rejectedArrivals: Set<UUID> = []
    }

    enum Phase: Equatable { case awaitingConfirmation, handedOff, cancelled, noClient, failed(String) }

    /// The newest first, at most `limit` of them.
    private(set) var entries: [Entry] = []
    static let limit = 50

    func entry(_ id: UUID) -> Entry? { entries.first { $0.id == id } }

    func isPanSou(_ requestID: UUID) -> Bool { entries.contains { $0.id == requestID } }

    /// Adds an entry at the front; the oldest fall off past the limit.
    func record(_ entry: Entry) {
        entries.removeAll { $0.id == entry.id }
        entries.insert(entry, at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
    }

    /// Moves an entry to a new phase. Unknown ids are ignored.
    func setPhase(_ phase: Phase, for id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].phase = phase
    }

    /// "Not this one" applies to the shown request, not to other pending shares that might have the same candidates.
    func reject(_ ids: Set<UUID>, for id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id && $0.phase == .handedOff }) else { return }
        entries[index].rejectedArrivals.formUnion(ids)
    }

    /// Render surfaces only.
    func seedForSnapshot(_ list: [Entry]) { entries = Array(list.prefix(Self.limit)) }
}

private let panSouHandoffsKey = FlayerSessionSlotKey<PanSouHandoffLog>("shell-home.panSouHandoffs")

/// Remembers which coordinator already carries the session's one chained callback, so that it is chained once per coordinator.
@MainActor private final class PanSouChainMarker { weak var coordinator: HandoffCoordinator? }
private let panSouChainKey = FlayerSessionSlotKey<PanSouChainMarker>("shell-home.panSouChain")

extension FlayerSession {
    /// The log of this run; built when first read.
    var panSouHandoffs: PanSouHandoffLog { slots.value(for: panSouHandoffsKey, orInsert: { PanSouHandoffLog() }) }

    /// The one call of the 影视 detail's 交给夸克保存…: queues the share for the confirmation sheet (`HandoffCoordinator.submitPanSou`, E2; the
    /// request always asks first) and notes it in the log. Returns the id of the request, throws a `VodPanSouError` (`.disabled` while
    /// 影视 or 网盘资源 is off). The log keeps what the call itself knows; what became of the request is read with
    /// `handoff.outcome(for:)` and, for a cancellation, from the form.
    @discardableResult
    func handOffPanSou(_ result: VodPanSouResult) throws -> UUID {
        let request = try handoff.submitPanSou(result.share)
        chainPanSouLogToCoordinator()
        let phase = handoff.outcome(for: request.id).map(PanSouHandoffLog.Phase.init(outcome:)) ?? .awaitingConfirmation
        panSouHandoffs.record(.init(id: request.id, title: result.title, hasExtractionCode: result.share.extractionCode != nil,
                                    submittedAt: Date(), phase: phase))
        return request.id
    }
}

extension FlayerSession {
    /// Advances the log when the coordinator reports confirmed PanSou requests (E2 / R3). The callback `makeHandoffCoordinator()` set
    /// (the watcher registration) is kept and runs first; this only adds to it. It is chained once per coordinator, and only after a
    /// submit was accepted, so a call refused while the feature or the master switch is off installs nothing. The closure finds the
    /// log of the session when it runs, so a log made later is served by the same closure. A cancelled request raises no callback;
    /// its phase stays with the form that cancelled it.
    private func chainPanSouLogToCoordinator() {
        let coordinator = handoff
        let marker = slots.value(for: panSouChainKey, orInsert: { PanSouChainMarker() })
        guard marker.coordinator !== coordinator else { return }
        marker.coordinator = coordinator
        let previous = coordinator.didHandOffPanSou
        coordinator.didHandOffPanSou = { [weak self] ids in
            previous?(ids)
            guard let self else { return }
            for id in ids { self.panSouHandoffs.setPhase(.handedOff, for: id) }
        }
    }

    /// Drops the log, so that the next read builds a new one (tests of the chaining).
    func resetPanSouHandoffsForTesting() { slots.set(nil, for: panSouHandoffsKey) }
}

extension PanSouHandoffLog.Phase {
    /// The phase a local hand-off result stands for. Not a statement that anything was saved to a cloud drive.
    init(outcome: HandoffOutcome) {
        switch outcome {
        case .handedOff: self = .handedOff
        case .noApplicationFound: self = .noClient
        case .failed(let error): self = .failed(error.message)
        }
    }
}
