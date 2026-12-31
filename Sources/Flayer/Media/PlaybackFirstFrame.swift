import CoreGraphics
import Foundation
import Observation

/// Which open has its first picture on the screen, as something views and the window can observe. The coordinator's generation says
/// which open is the current one (`PlaybackCoordinator.firstFramePresented`).
@MainActor
@Observable
final class PlaybackFirstFrame {
    private(set) var generation: UInt64?

    /// The size the picture is shown at, nil without one, and how often it changed.
    private(set) var displaySize: CGSize?
    private(set) var geometryRevision: UInt64 = 0

    func mark(_ opened: UInt64) { if generation != opened { generation = opened } }
    func reset() { if generation != nil { generation = nil } }
    func setDisplaySize(_ size: CGSize?) {
        let known = size.flatMap { $0.width.isFinite && $0.height.isFinite && $0.width > 0 && $0.height > 0 ? $0 : nil }
        guard known != displaySize else { return }
        displaySize = known; geometryRevision &+= 1
    }
}

/// Resources of one presentation revision. Owned and mutated by the coordinator on
/// main; their cancellation APIs can also retire them when that owner disappears.
/// No callback may retain the coordinator or this bag.
final class PlaybackFirstFrameWork {
    var task: Task<Void, Never>?
    var swap: (renderer: MPVRenderer, id: UUID)?
    var deadline: MPVDisplayAlarm?
    var swapBeforeDeadline = false
    var layerObservation: NSKeyValueObservation?

    func cancelDraw() {
        let observation = swap
        swap = nil
        swapBeforeDeadline = false
        deadline?.cancel()
        deadline = nil
        if let observation { observation.renderer.cancelSwapObservation(id: observation.id) }
    }

    func retire() {
        task?.cancel()
        task = nil
        cancelDraw()
        layerObservation?.invalidate()
        layerObservation = nil
    }

    deinit { retire() }
}
