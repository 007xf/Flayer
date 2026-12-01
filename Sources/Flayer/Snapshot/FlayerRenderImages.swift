import AppKit

/// Pictures generated in code for the snapshot command: the two video frames that on-video surfaces are
/// drawn over, and placeholder posters for the fixture library. Nothing here reads a file.
enum FlayerRenderImages {
    enum Frame: String, CaseIterable {
        case bright, dark
        /// Pure white, the worst case for every reading panel; only the surfaces that ask for it (`fixedFrame`) are drawn over it.
        case white
    }

    static func frame(_ frame: Frame) -> NSImage {
        // Drawn relative to the target rectangle, so one image fits any window size.
        NSImage(size: NSSize(width: 1280, height: 720), flipped: false) { rect in
            switch frame {
            case .bright: drawBrightFrame(in: rect)
            case .dark: drawDarkFrame(in: rect)
            case .white: NSColor.white.setFill(); rect.fill()
            }
            return true
        }
    }

    private static func gradient(_ stops: [(CGFloat, NSColor)]) -> NSGradient {
        NSGradient(colors: stops.map(\.1), atLocations: stops.map(\.0), colorSpace: .sRGB)!
    }

    /// Daylight scene: a pale sky with a light horizon, as in the design mock-up. The worst case for white text.
    private static func drawBrightFrame(in rect: NSRect) {
        let w = rect.width, h = rect.height
        let horizon = h * 0.38
        gradient([(0, NSColor(srgbRed: 0.78, green: 0.88, blue: 0.97, alpha: 1)),
                  (0.55, NSColor(srgbRed: 0.62, green: 0.80, blue: 0.96, alpha: 1)),
                  (1, NSColor(srgbRed: 0.36, green: 0.62, blue: 0.90, alpha: 1))])
            .draw(in: NSRect(x: 0, y: horizon, width: w, height: h - horizon), angle: 90)
        // Sun glow just above the horizon.
        gradient([(0, NSColor(srgbRed: 1, green: 0.98, blue: 0.9, alpha: 0.95)), (1, NSColor(srgbRed: 1, green: 0.98, blue: 0.9, alpha: 0))])
            .draw(fromCenter: NSPoint(x: w * 0.72, y: horizon + h * 0.08), radius: 0, toCenter: NSPoint(x: w * 0.72, y: horizon + h * 0.08), radius: h * 0.34, options: [])
        // Clouds.
        NSColor.white.withAlphaComponent(0.8).setFill()
        for (cx, cy, rx, ry) in [(0.18, 0.78, 0.10, 0.035), (0.27, 0.74, 0.07, 0.03), (0.52, 0.86, 0.12, 0.03), (0.86, 0.80, 0.08, 0.025)] as [(CGFloat, CGFloat, CGFloat, CGFloat)] {
            NSBezierPath(ovalIn: NSRect(x: w * (cx - rx), y: h * (cy - ry), width: w * rx * 2, height: h * ry * 2)).fill()
        }
        // Distant hills, then a pale lake.
        NSColor(srgbRed: 0.72, green: 0.82, blue: 0.88, alpha: 1).setFill()
        let hills = NSBezierPath()
        hills.move(to: NSPoint(x: 0, y: horizon))
        hills.curve(to: NSPoint(x: w * 0.35, y: horizon + h * 0.07), controlPoint1: NSPoint(x: w * 0.1, y: horizon + h * 0.12), controlPoint2: NSPoint(x: w * 0.22, y: horizon + h * 0.02))
        hills.curve(to: NSPoint(x: w * 0.7, y: horizon + h * 0.04), controlPoint1: NSPoint(x: w * 0.48, y: horizon + h * 0.12), controlPoint2: NSPoint(x: w * 0.58, y: horizon))
        hills.curve(to: NSPoint(x: w, y: horizon + h * 0.06), controlPoint1: NSPoint(x: w * 0.82, y: horizon + h * 0.09), controlPoint2: NSPoint(x: w * 0.92, y: horizon + h * 0.02))
        hills.line(to: NSPoint(x: w, y: horizon)); hills.close(); hills.fill()
        gradient([(0, NSColor(srgbRed: 0.93, green: 0.96, blue: 0.97, alpha: 1)), (1, NSColor(srgbRed: 0.68, green: 0.80, blue: 0.84, alpha: 1))])
            .draw(in: NSRect(x: 0, y: 0, width: w, height: horizon), angle: 90)
        // A light horizon line.
        NSColor.white.withAlphaComponent(0.85).setFill()
        NSRect(x: 0, y: horizon - 1.5, width: w, height: 3).fill()
    }

    /// Night scene: nearly black with a faint skyline. The worst case for dim secondary text.
    private static func drawDarkFrame(in rect: NSRect) {
        let w = rect.width, h = rect.height
        gradient([(0, NSColor(srgbRed: 0.03, green: 0.04, blue: 0.07, alpha: 1)), (1, NSColor(srgbRed: 0.07, green: 0.09, blue: 0.16, alpha: 1))])
            .draw(in: rect, angle: 90)
        gradient([(0, NSColor(srgbRed: 0.55, green: 0.62, blue: 0.8, alpha: 0.35)), (1, NSColor(srgbRed: 0.55, green: 0.62, blue: 0.8, alpha: 0))])
            .draw(fromCenter: NSPoint(x: w * 0.3, y: h * 0.72), radius: 0, toCenter: NSPoint(x: w * 0.3, y: h * 0.72), radius: h * 0.28, options: [])
        NSColor(srgbRed: 0.85, green: 0.88, blue: 0.95, alpha: 0.9).setFill()
        NSBezierPath(ovalIn: NSRect(x: w * 0.3 - 14, y: h * 0.72 - 14, width: 28, height: 28)).fill()
        NSColor.white.withAlphaComponent(0.5).setFill()
        var seed: UInt64 = 7
        for _ in 0..<60 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let x = CGFloat(seed >> 33 & 0xFFFF) / 65535 * w
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let y = h * 0.45 + CGFloat(seed >> 33 & 0xFFFF) / 65535 * h * 0.55
            NSRect(x: x, y: y, width: 1.5, height: 1.5).fill()
        }
        NSColor(srgbRed: 0.02, green: 0.025, blue: 0.04, alpha: 1).setFill()
        var x: CGFloat = 0
        var step: UInt64 = 3
        while x < w {
            step = step &* 6364136223846793005 &+ 1442695040888963407
            let bw = 24 + CGFloat(step >> 40 & 0x3F)
            let bh = h * (0.08 + CGFloat(step >> 33 & 0x7F) / 127 * 0.16)
            NSRect(x: x, y: 0, width: bw, height: bh).fill()
            x += bw + 2
        }
    }

    /// A placeholder poster: a gradient whose hue follows `seed`, with a simple play mark unless `playMark` is off
    /// (portraits and stills, where the mark would read as part of the interface). 16:9.
    static func poster(seed: Int, size: NSSize = NSSize(width: 324, height: 184), playMark: Bool = true) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            let hue = CGFloat((seed * 47) % 100) / 100
            gradient([(0, NSColor(hue: hue, saturation: 0.45, brightness: 0.55, alpha: 1)), (1, NSColor(hue: (hue + 0.12).truncatingRemainder(dividingBy: 1), saturation: 0.6, brightness: 0.28, alpha: 1))])
                .draw(in: rect, angle: 315)
            NSColor.white.withAlphaComponent(0.18).setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.width * 0.62, y: rect.height * 0.25, width: rect.height * 0.9, height: rect.height * 0.9)).fill()
            guard playMark else { return true }
            NSColor.white.withAlphaComponent(0.55).setFill()
            let play = NSBezierPath()
            play.move(to: NSPoint(x: rect.midX - 10, y: rect.midY - 14)); play.line(to: NSPoint(x: rect.midX + 14, y: rect.midY)); play.line(to: NSPoint(x: rect.midX - 10, y: rect.midY + 14)); play.close()
            play.fill()
            return true
        }
    }
}

/// Draws one of the fixture frames behind the interface, filling its bounds.
final class FlayerRenderFrameView: NSView {
    private let image: NSImage
    init(frame kind: FlayerRenderImages.Frame) {
        image = FlayerRenderImages.frame(kind)
        super.init(frame: .zero)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { false }
    /// Aspect fill, centred: a tall or narrow window crops the frame instead of stretching it.
    override func draw(_ dirtyRect: NSRect) {
        let scale = max(bounds.width / image.size.width, bounds.height / image.size.height)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        image.draw(in: NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height))
    }
}

/// Stand-in for the engine's video view, which the real window always stacks above the canvas and below the
/// interface: opaque and black, whatever the appearance and whether or not media is loaded. A surface that paints no
/// surface of its own therefore comes out black in a picture, as it does on screen.
final class FlayerRenderVideoStandIn: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        dirtyRect.fill()
    }
}
