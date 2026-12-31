import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Invented films for the pictures of the wide tiles: posters with a figure or a place and lettering, wide stills, and covers of live rooms.
/// Everything is drawn here; the tiles read files, so a scene writes what it needs into a folder of its own.
enum FlayerRenderTileArt {
    enum Film: Int, CaseIterable {
        case lighthouse, astronaut, train, portrait, desert, city

        /// Sky above, sky below, ground, light.
        fileprivate var colours: [NSColor] {
            func c(_ hex: UInt32) -> NSColor {
                NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
            }
            switch self {
            case .lighthouse: return [c(0x16324A), c(0x6F9DAE), c(0x0C1A26), c(0xFFE3A3)]
            case .astronaut: return [c(0x0B0B1E), c(0x4A2E73), c(0x120E24), c(0xF3EFFF)]
            case .train: return [c(0xF2B263), c(0xD8573C), c(0x3A1522), c(0xFFF1C9)]
            case .portrait: return [c(0x2B3A2E), c(0xB9A56B), c(0x141A14), c(0xF1D9B0)]
            case .desert: return [c(0x8FC7D9), c(0xF6DDB0), c(0xB4643A), c(0xFFFFFF)]
            case .city: return [c(0x1A0F2E), c(0xC03A6B), c(0x0D0818), c(0x57E3E8)]
            }
        }
    }

    // MARK: Drawing

    private static func image(_ size: CGSize, _ draw: (CGRect) -> Void) -> CGImage {
        let canvas = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: canvas, flipped: false)
        draw(CGRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return canvas.makeImage()!
    }

    static func poster(_ film: Film, title: String) -> CGImage {
        image(CGSize(width: 600, height: 900)) { rect in
            scene(film, in: rect, focus: CGPoint(x: 300, y: 520), unit: 300)
            NSGradient(starting: NSColor.black.withAlphaComponent(0.55), ending: NSColor.black.withAlphaComponent(0))?.draw(in: CGRect(x: 0, y: 0, width: 600, height: 260), angle: 90)
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 74, weight: .heavy), .foregroundColor: NSColor.white, .paragraphStyle: style, .kern: 6])
                .draw(in: CGRect(x: 20, y: 70, width: 560, height: 100))
            NSColor.white.withAlphaComponent(0.6).setFill()
            CGRect(x: 170, y: 50, width: 260, height: 4).fill()
        }
    }

    static func still(_ film: Film) -> CGImage {
        image(CGSize(width: 1280, height: 720)) { scene(film, in: $0, focus: CGPoint(x: 820, y: 380), unit: 250) }
    }

    /// A streamer before a wall of light; `size` may be upright.
    static func cover(_ film: Film, size: CGSize) -> CGImage {
        image(size) { rect in
            let c = film.colours, unit = min(rect.width, rect.height)
            NSGradient(colors: [c[2], c[0], c[1]])?.draw(in: rect, angle: 60)
            for (x, y, r) in [(0.12, 0.80, 0.16), (0.86, 0.72, 0.22), (0.72, 0.92, 0.10), (0.25, 0.45, 0.09)] as [(CGFloat, CGFloat, CGFloat)] {
                c[3].withAlphaComponent(0.16).setFill()
                NSBezierPath(ovalIn: CGRect(x: rect.width * x - unit * r, y: rect.height * y - unit * r, width: unit * r * 2, height: unit * r * 2)).fill()
            }
            // Upright: the face is in the upper third, as people hold a phone.
            let up = rect.height > rect.width
            person(at: CGPoint(x: rect.width * (up ? 0.5 : 0.44), y: rect.height * (up ? 0.70 : 0.56)), unit: unit * (up ? 0.62 : 0.72), colours: c, floor: rect)
        }
    }

    private static func person(at head: CGPoint, unit: CGFloat, colours c: [NSColor], floor: CGRect) {
        let skin = NSColor(srgbRed: 0.93, green: 0.76, blue: 0.62, alpha: 1), hair = c[2].blended(withFraction: 0.25, of: .black) ?? .black
        // Shoulders, neck, hair, face, eyes.
        c[1].blended(withFraction: 0.35, of: c[2])?.setFill()
        let body = NSBezierPath()
        body.move(to: CGPoint(x: head.x - unit * 0.62, y: floor.minY))
        body.curve(to: CGPoint(x: head.x, y: head.y - unit * 0.30), controlPoint1: CGPoint(x: head.x - unit * 0.60, y: head.y - unit * 0.40), controlPoint2: CGPoint(x: head.x - unit * 0.30, y: head.y - unit * 0.34))
        body.curve(to: CGPoint(x: head.x + unit * 0.62, y: floor.minY), controlPoint1: CGPoint(x: head.x + unit * 0.30, y: head.y - unit * 0.34), controlPoint2: CGPoint(x: head.x + unit * 0.60, y: head.y - unit * 0.40))
        body.close(); body.fill()
        skin.blended(withFraction: 0.2, of: .brown)?.setFill()
        CGRect(x: head.x - unit * 0.08, y: head.y - unit * 0.38, width: unit * 0.16, height: unit * 0.24).fill()
        hair.setFill()
        NSBezierPath(ovalIn: CGRect(x: head.x - unit * 0.25, y: head.y - unit * 0.26, width: unit * 0.50, height: unit * 0.58)).fill()
        skin.setFill()
        NSBezierPath(ovalIn: CGRect(x: head.x - unit * 0.18, y: head.y - unit * 0.24, width: unit * 0.36, height: unit * 0.44)).fill()
        NSColor.black.withAlphaComponent(0.75).setFill()
        for side in [-1, 1] as [CGFloat] { NSBezierPath(ovalIn: CGRect(x: head.x + side * unit * 0.075 - unit * 0.018, y: head.y - unit * 0.01, width: unit * 0.036, height: unit * 0.026)).fill() }
        CGRect(x: head.x - unit * 0.04, y: head.y - unit * 0.14, width: unit * 0.08, height: unit * 0.012).fill()
    }

    private static func scene(_ film: Film, in rect: CGRect, focus: CGPoint, unit: CGFloat) {
        let c = film.colours, w = rect.width, h = rect.height, horizon = h * 0.30
        NSGradient(starting: c[1], ending: c[0])?.draw(in: rect, angle: 90)
        func glow(_ at: CGPoint, _ radius: CGFloat, _ alpha: CGFloat) {
            NSGradient(starting: c[3].withAlphaComponent(alpha), ending: c[3].withAlphaComponent(0))?.draw(fromCenter: at, radius: 0, toCenter: at, radius: radius, options: [])
        }
        func disc(_ at: CGPoint, _ radius: CGFloat, _ colour: NSColor) {
            colour.setFill()
            NSBezierPath(ovalIn: CGRect(x: at.x - radius, y: at.y - radius, width: radius * 2, height: radius * 2)).fill()
        }
        func shape(_ points: [(CGFloat, CGFloat)], _ colour: NSColor) {
            let path = NSBezierPath()
            for (index, p) in points.enumerated() { index == 0 ? path.move(to: CGPoint(x: p.0, y: p.1)) : path.line(to: CGPoint(x: p.0, y: p.1)) }
            path.close(); colour.setFill(); path.fill()
        }
        func ridge(_ base: CGFloat, _ height: CGFloat, _ phase: CGFloat, _ colour: NSColor) {
            shape([(0, 0)] + stride(from: CGFloat(0), through: w, by: w / 60).map { ($0, base + height * (sin($0 / w * 7 + phase) * 0.6 + sin($0 / w * 17 + phase * 2) * 0.25)) } + [(w, 0)], colour)
        }
        switch film {
        case .lighthouse:
            glow(CGPoint(x: focus.x, y: focus.y + unit * 0.62), unit * 1.5, 0.8)
            shape([(focus.x, focus.y + unit * 0.62), (0, focus.y + unit * 0.95), (0, focus.y + unit * 0.45)], c[3].withAlphaComponent(0.20))
            ridge(horizon * 0.7, h * 0.03, 1, c[2].blended(withFraction: 0.35, of: c[1]) ?? c[2])
            shape([(focus.x - unit * 0.20, horizon * 0.8), (focus.x - unit * 0.12, focus.y + unit * 0.5), (focus.x + unit * 0.12, focus.y + unit * 0.5), (focus.x + unit * 0.20, horizon * 0.8)], NSColor(white: 0.93, alpha: 1))
            for step in [0.05, 0.45] as [CGFloat] { CGRect(x: focus.x - unit * 0.17, y: horizon + (focus.y - horizon) * step + unit * 0.1, width: unit * 0.34, height: unit * 0.16).fill(c[1].blended(withFraction: 0.6, of: .red)) }
            CGRect(x: focus.x - unit * 0.10, y: focus.y + unit * 0.5, width: unit * 0.20, height: unit * 0.22).fill(c[3])
            shape([(focus.x - unit * 0.15, focus.y + unit * 0.72), (focus.x, focus.y + unit * 0.88), (focus.x + unit * 0.15, focus.y + unit * 0.72)], c[2])
            ridge(horizon * 0.65, h * 0.05, 3, c[2])
        case .astronaut:
            var seed: UInt64 = 11
            for _ in 0..<150 {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let x = CGFloat(seed >> 33 & 0xFFFF) / 65535 * w
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                disc(CGPoint(x: x, y: CGFloat(seed >> 33 & 0xFFFF) / 65535 * h), CGFloat(seed >> 60) / 9 + 0.6, c[3].withAlphaComponent(0.8))
            }
            disc(CGPoint(x: focus.x, y: focus.y), unit * 0.92, c[1].blended(withFraction: 0.35, of: c[3]) ?? c[1])
            disc(CGPoint(x: focus.x + unit * 0.14, y: focus.y + unit * 0.1), unit * 0.86, c[1])
            shape([(focus.x - unit * 0.40, focus.y - unit * 0.95), (focus.x - unit * 0.34, focus.y - unit * 0.1), (focus.x + unit * 0.34, focus.y - unit * 0.1), (focus.x + unit * 0.40, focus.y - unit * 0.95)], NSColor(white: 0.88, alpha: 1))
            disc(CGPoint(x: focus.x, y: focus.y + unit * 0.12), unit * 0.34, NSColor(white: 0.95, alpha: 1))
            disc(CGPoint(x: focus.x, y: focus.y + unit * 0.12), unit * 0.25, c[2])
            disc(CGPoint(x: focus.x + unit * 0.09, y: focus.y + unit * 0.2), unit * 0.05, c[3])
            ridge(horizon * 0.55, h * 0.03, 2, c[2])
        case .train:
            disc(CGPoint(x: focus.x, y: focus.y + unit * 0.3), unit * 0.5, c[3])
            glow(CGPoint(x: focus.x, y: focus.y + unit * 0.3), unit * 1.6, 0.6)
            ridge(horizon * 1.25, h * 0.05, 0.4, c[1].blended(withFraction: 0.45, of: c[2]) ?? c[1])
            CGRect(x: 0, y: horizon * 0.86, width: w, height: h * 0.012).fill(c[2])
            for x in stride(from: CGFloat(0), to: w, by: unit * 0.42) { CGRect(x: x, y: 0, width: unit * 0.05, height: horizon * 0.86).fill(c[2]) }
            for car in 0..<4 {
                let x = focus.x - unit * 1.05 + CGFloat(car) * unit * 0.62
                NSBezierPath(roundedRect: CGRect(x: x, y: horizon * 0.86 + h * 0.012, width: unit * 0.58, height: unit * 0.30), xRadius: unit * 0.05, yRadius: unit * 0.05).fill(c[2])
                for window in 0..<4 { CGRect(x: x + unit * (0.05 + 0.13 * CGFloat(window)), y: horizon * 0.86 + h * 0.012 + unit * 0.14, width: unit * 0.09, height: unit * 0.09).fill(c[3]) }
            }
            ridge(horizon * 0.30, h * 0.03, 2.2, c[2].blended(withFraction: 0.3, of: .black) ?? c[2])
        case .portrait:
            glow(CGPoint(x: focus.x + unit * 0.5, y: focus.y + unit * 0.4), unit * 1.8, 0.75)
            person(at: CGPoint(x: focus.x, y: focus.y + unit * 0.12), unit: unit * 1.45, colours: c, floor: rect)
        case .desert:
            disc(CGPoint(x: focus.x + unit * 0.45, y: focus.y + unit * 0.75), unit * 0.16, c[3])
            ridge(horizon * 1.5, h * 0.05, 5, c[2].blended(withFraction: 0.55, of: c[1]) ?? c[2])
            shape([(focus.x - unit * 0.9, horizon * 0.9), (focus.x - unit * 0.1, focus.y + unit * 0.35), (focus.x + unit * 0.75, horizon * 0.9)], c[2].blended(withFraction: 0.25, of: c[1]) ?? c[2])
            shape([(focus.x - unit * 0.1, focus.y + unit * 0.35), (focus.x + unit * 0.05, horizon * 0.9), (focus.x + unit * 0.75, horizon * 0.9)], c[2].blended(withFraction: 0.35, of: .black) ?? c[2])
            ridge(horizon * 0.8, h * 0.06, 1.4, c[2])
            ridge(horizon * 0.4, h * 0.05, 3.4, c[2].blended(withFraction: 0.25, of: .black) ?? c[2])
        case .city:
            glow(CGPoint(x: focus.x, y: focus.y), unit * 1.6, 0.35)
            var seed: UInt64 = 5
            for layer in 0..<2 {
                var x: CGFloat = -10
                while x < w {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    let width = unit * (0.16 + CGFloat(seed >> 60) / 90), top = horizon + unit * (layer == 0 ? 0.9 : 0.35) * CGFloat(seed >> 40 & 255) / 255 + unit * (layer == 0 ? 0.5 : 0.1)
                    CGRect(x: x, y: 0, width: width, height: top).fill(layer == 0 ? c[0].blended(withFraction: 0.35, of: c[1]) : c[2])
                    if layer == 1 {
                        for row in stride(from: unit * 0.08, to: top - unit * 0.06, by: unit * 0.09) {
                            seed = seed &* 6364136223846793005 &+ 1442695040888963407
                            for column in 0..<2 where seed >> (40 + column) & 1 == 1 { CGRect(x: x + width * (0.2 + 0.4 * CGFloat(column)), y: row, width: width * 0.18, height: unit * 0.035).fill(c[3].withAlphaComponent(0.85)) }
                        }
                    }
                    x += width + 3
                }
            }
        }
    }

    // MARK: Files

    @discardableResult
    static func write(_ picture: CGImage, to url: URL, modified: Date? = nil) -> URL {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let out = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(out, picture, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
            CGImageDestinationFinalize(out)
        }
        if let modified { try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
        return url
    }
}

private extension CGRect {
    func fill(_ colour: NSColor?) { colour?.setFill(); NSBezierPath(rect: self).fill() }
}

private extension NSBezierPath {
    func fill(_ colour: NSColor) { colour.setFill(); fill() }
}
