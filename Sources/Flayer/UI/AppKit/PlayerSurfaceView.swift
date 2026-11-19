import AppKit
import AVFoundation

/// Hosts the shared AVPlayerLayer for the main and mini windows.
final class PlayerSurfaceView: NSView {
    var onDoubleClick: (() -> Void)?
    var onClick: (() -> Void)?
    /// Called with (dx, dy) while dragging; used for 360/180 VR panning.
    var onPan: ((CGFloat, CGFloat) -> Void)?
    private var lastDragPoint: NSPoint?

    private let playerLayer: AVPlayerLayer

    init(player: AVPlayer) {
        playerLayer = AVPlayerLayer(player: player)
        playerLayer.videoGravity = .resizeAspect
        super.init(frame: .zero)
        wantsLayer = true
        layer = playerLayer
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        lastDragPoint = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2 {
            onDoubleClick?()
        } else {
            onClick?()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let last = lastDragPoint, let onPan else { return }
        let point = convert(event.locationInWindow, from: nil)
        let dx = point.x - last.x
        let dy = point.y - last.y
        guard abs(dx) > 1 || abs(dy) > 1 else { return }
        lastDragPoint = point
        onPan(dx, dy)
    }

    override func mouseUp(with event: NSEvent) {
        lastDragPoint = nil
    }

    func setGravity(_ gravity: AVLayerVideoGravity) {
        playerLayer.videoGravity = gravity
    }
}