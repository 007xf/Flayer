import AppKit
import SwiftUI

/// The real sidebar material behind a sidebar column: an `NSVisualEffectView` with material `.sidebar`, blending behind the
/// window and following the window's active state, as Finder, Music and the TV app do. Under Reduce Transparency it is the
/// opaque panel colour; in an offscreen snapshot (which cannot capture a material) it is a flat tint equal to the colour the
/// pictures have always shown for the sidebar. Use it as a background: `.background(FlayerSidebarBackground())`; it ignores the top safe area, so the
/// material runs behind the title bar to y = 0 of the window. In the room it draws nothing: the ground of the window is the film.
struct FlayerSidebarBackground: View {
    @Environment(\.flayerReduceTransparency) private var reduceTransparency
    @Environment(\.flayerSnapshot) private var snapshot
    @Environment(\.flayerFamily) private var family

    var body: some View {
        fill.ignoresSafeArea(.container, edges: .top)
    }

    /// The fill itself; `body` lets it run under the title-bar strip so the sidebar reaches the top edge of the window.
    @ViewBuilder private var fill: some View {
        if family == .room {
            Color.clear
        } else if reduceTransparency {
            FlayerPalette.Surface.panel
        } else if snapshot?.standInGlass == true {
            FlayerSnapshotContext.sidebarTint
        } else {
            SidebarEffectView()
        }
    }
}

struct SidebarEffectView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView { Self.makeView() }

    static func makeView() -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
