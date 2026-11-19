import AppKit
import QuartzCore

/// Root view of the player window. It paints the canvas behind the picture: black while media is loaded (video is
/// letterboxed on black, whatever the system appearance) and the system window background on the home screen, so the
/// home screen follows light and dark. The change between the two uses the standard motion curve and a short fade under
/// Reduce Motion; an appearance change repaints at once.
@MainActor
final class FlayerCanvasView: NSView {
    /// The canvas colour for each state, resolved against the window's appearance when it is drawn.
    static func canvasColor(showsMedia: Bool) -> NSColor {
        showsMedia ? NSColor.black : FlayerPalette.Surface.nsBackground
    }

    var showsMedia = false {
        didSet {
            guard oldValue != showsMedia else { return }
            applyColor(animated: window != nil)
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() { applyColor(animated: false) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor(animated: false)
    }

    private func applyColor(animated: Bool) {
        guard let layer else { return }
        var target = NSColor.black.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { target = Self.canvasColor(showsMedia: showsMedia).cgColor }
        let previous = layer.backgroundColor
        layer.backgroundColor = target
        window?.backgroundColor = Self.canvasColor(showsMedia: showsMedia)
        guard animated, let previous, previous != target else { return }
        let fade = CABasicAnimation(keyPath: "backgroundColor")
        fade.fromValue = previous
        fade.toValue = target
        fade.duration = FlayerMotion.duration(FlayerMotion.standard)
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(fade, forKey: "flayer.canvas")
    }
}
