import Foundation

/// Wall time is read once per lease, because expiry is an absolute server timestamp.
/// All elapsed time after that is monotonic, including stall detection after a DVR rewind.
struct LiveWatchdogState {
    enum Decision: Equatable { case wait, recover, renew }
    private(set) var progressAt: TimeInterval = 0
    private var position: Double = 0
    private var renewAt: TimeInterval?
    private var examinedLease: Date?

    mutating func opened(_ candidate: LiveStreamCandidate?, position: Double, wall: Date, uptime: TimeInterval) {
        self.position = position; progressAt = uptime
        examinedLease = nil; renewAt = nil
        guard let candidate, let expiry = candidate.expiresAt,
              candidate.transport == .hls || candidate.transport == .dash else { return }
        // A running FLV/HTTP connection doesn't need to be torn down merely because
        // its URL can no longer start a new connection. Segmented streams do renew.
        let lifetime = max(0, expiry.timeIntervalSince(wall))
        let margin = min(120, lifetime * 0.2)
        examinedLease = expiry; renewAt = uptime + max(1, lifetime - margin)
    }

    mutating func decision(position: Double, wantsPlayback: Bool, loading: Bool, recording: Bool,
                           buffering: Bool, failed: Bool, uptime: TimeInterval) -> Decision {
        if !wantsPlayback || loading {
            self.position = position; progressAt = uptime; return .wait
        }
        if position.isFinite, abs(position - self.position) > 0.01 {
            self.position = position; progressAt = uptime
        }
        let idle = max(0, uptime - progressAt)
        if failed || idle > (buffering ? 6 : 12) { return .recover }
        if !recording, let renewAt, uptime >= renewAt {
            self.renewAt = nil // At most one speculative request per installed lease.
            return .renew
        }
        return .wait
    }
    func gainedLease(_ next: LiveStreamCandidate) -> Bool {
        guard let old = examinedLease else { return true }
        return next.expiresAt.map { $0 > old.addingTimeInterval(1) } ?? (next.transport == .flv)
    }
}
