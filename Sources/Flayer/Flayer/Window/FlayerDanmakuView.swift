import AppKit
import QuartzCore

/// Lane-based danmaku renderer. Pure presentation: the backend supplies items
/// through `danmakuStream()`; this view never intercepts mouse events.
@MainActor
final class FlayerDanmakuView: NSView {
    var opacity: Double = 0.85 { didSet { layer?.opacity = Float(opacity) } }
    var speed: Double = 1
    /// Fraction of the view height used for scrolling comments.
    var area: Double = 0.5
    var fontScale: Double = 1
    /// Fraction of lanes used for scrolling comments.
    var density: Double = 1
    var filter = FlayerDanmakuFilter("")
    /// Follows playback: paused comments stop where they are, and on-demand comments move at the playback rate.
    var paused = false { didSet { if paused != oldValue { applyClock() } } }
    var rate: Double = 1 { didSet { if rate != oldValue, !paused { applyClock() } } }
    /// Replaces the clock that lane bookkeeping reads (tests only). Animations always run on the real layer clock.
    var timeSource: (@MainActor () -> CFTimeInterval)?
    private var laneFreeAt: [CFTimeInterval] = []
    private var topLaneFreeAt: [CFTimeInterval] = []
    /// Delivers the attached stream; it ends when the stream finishes.
    private(set) var task: Task<Void, Never>?
    private var laneHeight: CGFloat { 30 * CGFloat(max(0.6, fontScale)) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func attach(_ stream: AsyncStream<FlayerDanmakuItem>?) {
        task?.cancel()
        clear()
        guard let stream else { return }
        task = Task { [weak self] in
            for await item in stream {
                guard let self, !Task.isCancelled else { return }
                self.show(item)
            }
        }
    }

    /// Comment animations and lane timing run on this layer's own clock. Re-anchoring it at the
    /// current instant keeps local time continuous while the speed changes (0 when paused).
    private func applyClock() {
        guard let root = layer else { return }
        let global = CACurrentMediaTime()
        let local = root.convertTime(global, from: nil)
        let parent = root.superlayer?.convertTime(global, from: nil) ?? global
        root.beginTime = parent
        root.timeOffset = local
        root.speed = paused ? 0 : Float(max(0.1, rate))
    }

    /// Current time on the comment clock (frozen while paused).
    var clockTime: CFTimeInterval { layer?.convertTime(CACurrentMediaTime(), from: nil) ?? CACurrentMediaTime() }

    func clear() {
        layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
        laneFreeAt.removeAll()
        topLaneFreeAt.removeAll()
    }

    private func show(_ item: FlayerDanmakuItem) {
        guard let root = layer, bounds.width > 100, !isHiddenOrHasHiddenAncestor, !paused, filter.allows(item.text) else { return }
        let scale = window?.backingScaleFactor ?? 2
        let fontSize = 22 * CGFloat(item.fontScale) * CGFloat(fontScale)
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.85)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = .zero
        let color = NSColor(red: CGFloat((item.colorRGB >> 16) & 0xFF) / 255,
                            green: CGFloat((item.colorRGB >> 8) & 0xFF) / 255,
                            blue: CGFloat(item.colorRGB & 0xFF) / 255, alpha: 1)
        let text = NSAttributedString(string: item.text, attributes: [
            .font: font, .foregroundColor: color, .shadow: shadow,
            .strokeColor: NSColor.black.withAlphaComponent(0.6), .strokeWidth: -2,
        ])
        let size = text.size()
        let textLayer = CATextLayer()
        textLayer.string = text
        textLayer.contentsScale = scale
        textLayer.frame = CGRect(x: 0, y: 0, width: ceil(size.width) + 4, height: ceil(size.height))
        let now = timeSource?() ?? clockTime

        switch item.mode {
        case .scroll:
            let lanes = max(1, Int(Double(Int(bounds.height * area / laneHeight)) * min(max(density, 0.1), 1)))
            if laneFreeAt.count != lanes { laneFreeAt = Array(repeating: 0, count: lanes) }
            guard let lane = laneFreeAt.indices.first(where: { laneFreeAt[$0] <= now }) else { return }
            let duration = 8.0 / max(speed, 0.25)
            let distance = bounds.width + textLayer.frame.width
            // A lane frees once the tail has cleared the right edge.
            laneFreeAt[lane] = now + duration * Double(textLayer.frame.width + 24) / Double(distance)
            textLayer.position = CGPoint(x: bounds.width + textLayer.frame.width / 2, y: CGFloat(lane) * laneHeight + laneHeight / 2 + 8)
            root.addSublayer(textLayer)
            let move = CABasicAnimation(keyPath: "position.x")
            move.fromValue = bounds.width + textLayer.frame.width / 2
            move.toValue = -textLayer.frame.width / 2
            move.duration = duration
            move.isRemovedOnCompletion = false
            move.fillMode = .forwards
            CATransaction.begin()
            CATransaction.setCompletionBlock { textLayer.removeFromSuperlayer() }
            textLayer.add(move, forKey: "scroll")
            CATransaction.commit()
        case .top, .bottom:
            let lanes = max(1, Int(bounds.height * 0.25 / laneHeight))
            if topLaneFreeAt.count != lanes { topLaneFreeAt = Array(repeating: 0, count: lanes) }
            guard let lane = topLaneFreeAt.indices.first(where: { topLaneFreeAt[$0] <= now }) else { return }
            topLaneFreeAt[lane] = now + 4
            let y = item.mode == .top
                ? CGFloat(lane) * laneHeight + laneHeight / 2 + 8
                : bounds.height - 120 - CGFloat(lane) * laneHeight
            textLayer.position = CGPoint(x: bounds.midX, y: y)
            root.addSublayer(textLayer)
            // Timed by the layer clock (not the wall clock) so pausing holds fixed comments too.
            let hold = CABasicAnimation(keyPath: "opacity")
            hold.fromValue = 1; hold.toValue = 1; hold.duration = 4
            hold.isRemovedOnCompletion = false; hold.fillMode = .forwards
            CATransaction.begin()
            CATransaction.setCompletionBlock { textLayer.removeFromSuperlayer() }
            textLayer.add(hold, forKey: "hold")
            CATransaction.commit()
        }
    }
}
