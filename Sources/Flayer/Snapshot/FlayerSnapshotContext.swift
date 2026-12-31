import SwiftUI

/// What an offscreen snapshot (`--render-ui`) injects into the views it hosts. Views never depend on it
/// for behaviour: it only replaces what cannot be captured offscreen (glass, blur) and expands controls
/// that otherwise appear on hover.
struct FlayerSnapshotContext: Equatable {
    /// Draw a flat tint where the views ask for glass or a material.
    var standInGlass = true
    /// Draw the branches used before macOS 26 (materials over a dark underlay, tinted fills) instead of the Liquid Glass
    /// ones. A material itself cannot be captured offscreen, so those pictures show the underlay and outline that keep
    /// the content legible when the material contributes nothing: the conservative case.
    var legacyMaterials = false
    /// Show controls that are normally revealed by hovering (the volume slider).
    var expandedControls = false
    /// Freeze the home screen's launch moment at this fraction (0...1) of its length; nil: no launch moment.
    var launchProgress: Double?
    /// The home screen is scrolled to its poster wall (the content under the top row), and shows the drag-over state.
    var homeScrolled = false
    var dropTargeted = false
    /// The home screen shows its 最近播放 page.
    var homeRecentsPage = false
    /// The detail page's poster is photographed under the pointer (the play circle) or with keyboard focus (the ring and the circle).
    var detailPoster: DetailPosterState?
    /// Display only: the properties sheet still reads metadata from the fixture file.
    var propertiesFolder: String?

    enum DetailPosterState: Equatable { case hover, focus }

    /// The flat colours used in place of one glass level: an underlay and a slight lift on top of it.
    struct Tone {
        let base: Color
        let lift: Color
    }

    /// What the offscreen snapshots draw where the real window has the sidebar material (a material cannot be captured): the
    /// material's approximate colour over the window, light about sRGB 236/236/238, dark about 40/40/42. Snapshots only.
    static let sidebarTint = Color.dynamic(light: 0xECECEE, dark: 0x28282A)
    /// What the offscreen snapshots draw where the home screen's top row has its material once the content has scrolled under it.
    static let topBarTint = FlayerPalette.Surface.panel.opacity(0.90)

    static func standIn(_ level: FlayerGlassLevel, family: FlayerFamily, reading: Bool = false) -> Tone {
        FlayerSnapshotRecorder.noteStandIn("glass." + (family == .onVideo ? "onVideo." : family == .room ? "room." : "surface.") + String(describing: level))
        switch (level, family) {
        case (.prominent, _): return Tone(base: FlayerPalette.accent.opacity(0.92), lift: .clear)
        case (.live, _): return Tone(base: FlayerPalette.live.opacity(0.92), lift: .clear)
        case (.chrome, .onVideo), (.clear, .onVideo): return Tone(base: reading ? FlayerPalette.OnVideo.panelFill : FlayerPalette.OnVideo.hudFill, lift: Color.white.opacity(0.06))
        // Glass in the room takes the film's colour; the stand-in is the ink's own darkness.
        case (.chrome, .room), (.clear, .room): return Tone(base: Color.black.opacity(0.34), lift: Color.white.opacity(0.10))
        // A floating panel over the home surface is the window background at 96 % (a material cannot be captured offscreen).
        case (.chrome, .surface), (.clear, .surface): return Tone(base: FlayerPalette.Surface.background.opacity(FlayerMetrics.panelSurfaceOpacity), lift: .clear)
        }
    }
}

private struct FlayerSnapshotContextKey: EnvironmentKey {
    static let defaultValue: FlayerSnapshotContext? = nil
}

extension EnvironmentValues {
    var flayerSnapshot: FlayerSnapshotContext? {
        get { self[FlayerSnapshotContextKey.self] }
        set { self[FlayerSnapshotContextKey.self] = newValue }
    }
}

/// True only while `--render-ui` runs: a few views that stand down in the isolated GUI-test environment
/// (the NAS browser) show their real content so that they can be photographed with fixture data.
enum FlayerSnapshotMode {
    nonisolated(unsafe) static var isActive = false
}

/// Records which stand-ins the last picture used, for its JSON sidecar.
enum FlayerSnapshotRecorder {
    nonisolated(unsafe) private static var counts: [String: Int] = [:]
    private static let lock = NSLock()

    static func noteStandIn(_ name: String) {
        guard FlayerSnapshotMode.isActive else { return }
        lock.lock(); counts[name, default: 0] += 1; lock.unlock()
    }

    static func reset() { lock.lock(); counts = [:]; lock.unlock() }

    static func used() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return counts.keys.sorted()
    }
}
