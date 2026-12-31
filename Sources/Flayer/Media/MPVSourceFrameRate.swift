/// The rate reported as media metadata, separately from the live display statistic.
struct MPVSourceFrameRate {
    private var stated: Double?
    private var held: Double?
    private var changedSnapshots = 0

    mutating func reset() { self = Self() }

    mutating func value(container: Double?, estimate: Double?) -> Double? {
        // What the file states stays valid while mpv cannot say it for a moment. The estimate may be that of a filter's output.
        if let container, container.isFinite, (1...480).contains(container) { stated = container }
        if let stated { return stated }
        if let estimate, estimate.isFinite, estimate > 0 {
            if let held {
                if abs(estimate - held) > held * 0.05 {
                    changedSnapshots += 1
                    if changedSnapshots == 10 {
                        self.held = estimate
                        changedSnapshots = 0
                    }
                } else {
                    changedSnapshots = 0
                }
            } else {
                held = estimate
            }
        } else {
            // A missing sample interrupts the run, but does not discard the held rate.
            changedSnapshots = 0
        }
        return held
    }
}
