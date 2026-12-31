import AppKit
import Observation
import SwiftUI

/// What a window lends to a dialog that is laid over it: its ground, the switch that makes its page sink, the layout of the page and
/// the film that plays. The main window's overlay host registers it; a window without one gets a dialog with a ground of its own.
@MainActor
@Observable
final class RoomSurroundings {
    @ObservationIgnored let stage: RoomStage
    @ObservationIgnored let cover: RoomCover
    var frame: RoomLayout.Frame?
    var film: RoomFilm?

    init(stage: RoomStage, cover: RoomCover) {
        self.stage = stage
        self.cover = cover
    }

    /// While something with this id lies over the window its page is gone and the ground is out of focus.
    func set(_ id: UUID, covers: Bool) {
        cover.set(id, covers: covers)
        stage.setCovered(id, covers)
    }

    // MARK: Windows

    private static let windows = NSMapTable<NSWindow, RoomSurroundings>.weakToWeakObjects()

    static func of(_ window: NSWindow) -> RoomSurroundings? { windows.object(forKey: window) }

    /// The main window's, for a window that has none: the small windows show the same film.
    static var any: RoomSurroundings? { windows.objectEnumerator()?.nextObject() as? RoomSurroundings }

    fileprivate func attach(to window: NSWindow?) {
        guard let window else { return }
        Self.windows.setObject(self, forKey: window)
    }
}

/// Registers the surroundings for the window this view is in. Nothing is drawn.
struct RoomSurroundingsAnchor: NSViewRepresentable {
    let surroundings: RoomSurroundings

    final class Probe: NSView {
        var surroundings: RoomSurroundings?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            surroundings?.attach(to: window)
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.surroundings = surroundings
        return probe
    }

    func updateNSView(_ view: Probe, context: Context) {}
}
