import AppKit

/// The menu-bar glyph: the Flayer ribbon (an open play triangle whose left edge curls into a pointed end), drawn in code from the
/// design's vector paths (flayer-menubar-A-ribbon-flick.svg revision 2, 18 x 18 pt, y down; the vertical band is x 3-5, whole pixels at 1x and 2x). Black on clear and a template image, so the
/// system tints it for light and dark bars and the pressed state. It does not change with the playback state.
enum FlayerMenuBarGlyph {
    static let size = NSSize(width: 18, height: 18)

    static func image() -> NSImage {
        let image = NSImage(size: size, flipped: true) { _ in
            NSColor.black.setFill()
            for path in paths() { path.fill() }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Flayer"
        return image
    }

    /// Each subpath of the SVG as its own filled shape (non-zero rule).
    static func paths() -> [NSBezierPath] {
        func polygon(_ points: [(CGFloat, CGFloat)]) -> NSBezierPath {
            let path = NSBezierPath()
            path.move(to: NSPoint(x: points[0].0, y: points[0].1))
            for point in points.dropFirst() { path.line(to: NSPoint(x: point.0, y: point.1)) }
            path.close()
            return path
        }
        func dot(_ x: CGFloat, _ y: CGFloat) -> NSBezierPath { NSBezierPath(ovalIn: NSRect(x: x - 1, y: y - 1, width: 2, height: 2)) }
        // Draw the vertical band and the top-left curl as one continuous subpath so there is no converging seam or hairline at (3.0, 6.6)
        // at any scale (including 144 pt).
        let bandWithCurl = NSBezierPath()
        bandWithCurl.move(to: NSPoint(x: 3.0, y: 15.5))
        bandWithCurl.line(to: NSPoint(x: 3.0, y: 6.6))
        bandWithCurl.curve(to: NSPoint(x: 7.5, y: 1.0), controlPoint1: NSPoint(x: 3.0, y: 3.6), controlPoint2: NSPoint(x: 4.65, y: 1.75))
        bandWithCurl.curve(to: NSPoint(x: 7.3, y: 4.55), controlPoint1: NSPoint(x: 6.8, y: 1.95), controlPoint2: NSPoint(x: 6.65, y: 3.15))
        bandWithCurl.line(to: NSPoint(x: 5.0, y: 5.45))
        bandWithCurl.line(to: NSPoint(x: 5.0, y: 15.5))
        bandWithCurl.close()
        return [
            bandWithCurl,
            polygon([(4.463, 16.386), (15.463, 10.636), (14.537, 8.864), (3.537, 14.614)]),
            polygon([(15.463, 8.864), (4.463, 3.114), (3.537, 4.886), (14.537, 10.636)]),
            dot(4.0, 15.5), dot(15.0, 9.75),
        ]
    }
}
