import Foundation
import AppKit
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

/// What a generated poster is made from.
public struct GeneratedPosterContent: Sendable {
    /// The title the poster stands for. Nothing of it is written on the poster: only its first character is used, as a large quiet
    /// glyph (the title and the year are shown under the tile, never twice).
    public var title: String
    /// The chosen frame; nil gives the title-only variant.
    public var frame: RGBFrame?
    /// Decides the composition and the colours of the title-only ground (through a stable hash). Defaults to the title.
    public var seed: String

    public init(title: String, frame: RGBFrame? = nil, seed: String? = nil) {
        self.title = title
        self.frame = frame
        self.seed = seed ?? title
    }
}

/// Draws the poster Flayer shows when no artwork was found: 2:3, Core Graphics only, the same input giving the same pixels on the
/// same machine, and no text on it. With a frame: the frame fills the upper part edge to edge and fades through an alpha mask into
/// its own blurred, darkened self laid over the whole poster. Without a frame: a calm gradient ground in one of twelve palettes, one
/// of eight compositions (sun and horizon, ring, bands, arches, dots, ridges, curtain, overlap) in the palette's light tint, and the
/// first character of the title, large and faint in a corner of the composition's clear area (none for the compositions that fill the poster). The palette and the composition come from a stable hash of the
/// seed (the title key), so a title keeps its poster and a wall of posters does not repeat itself from tile to tile.
/// It makes no attempt to look like a studio poster.
public enum GeneratedPosterRenderer {
    /// Bump when the drawing changes, so stored posters are redrawn.
    public static let version = 6
    public static let defaultWidth = 600
    public static let compositionCount = 8
    public static let paletteCount = 12

    // Layout in units of a 600 point wide poster; everything scales with the real width.
    private static let design: CGFloat = 600

    public static func height(forWidth width: Int) -> Int { width * 3 / 2 }

    /// The composition (0..<8) and the palette (0..<12) a seed gets. A 64-bit FNV-1a hash of the lowercased seed, finished with a
    /// mixing step, so that near-identical keys differ in every field; not `hashValue`, which is seeded per process.
    public static func style(forSeed seed: String) -> (composition: Int, palette: Int) {
        let hash = mixedHash(seed)
        return (Int((hash >> 20) % UInt64(compositionCount)), Int((hash >> 41) % UInt64(paletteCount)))
    }

    /// The two colours of the ground a seed gets (the top and the bottom of the poster's gradient): the drive browser's generated 16:9 tile uses
    /// the same palette, so a series keeps one look from its poster to its episodes.
    static func groundColors(forSeed seed: String) -> (top: NSColor, bottom: NSColor) {
        let hash = mixedHash(seed)
        let palette = Palette(index: style(forSeed: seed).palette, variant: hash)
        return (palette.top, palette.bottom)
    }

    /// Everything that makes two posters of the same composition differ: the composition, the palette, whether the motif is mirrored and
    /// which side the glyph sits on (nil when the composition draws no glyph). Used by the tests to see how often neighbours look alike.
    static func variant(forSeed seed: String) -> (composition: Int, palette: Int, mirrored: Bool, glyphOnRight: Bool?) {
        let hash = mixedHash(seed), base = style(forSeed: seed)
        let placement = glyphPlacement(hash: hash, composition: base.composition, width: design, height: CGFloat(height(forWidth: Int(design))))
        return (base.composition, base.palette, (hash >> 3) & 1 == 1, placement?.onRight)
    }

    /// Where the faint initial may be drawn: the composition's clear area (in the poster's pixel space, y up), the edge it bleeds off
    /// and the side it sits on. nil for the compositions whose motif fills the poster. The drawing and the tests share this.
    struct GlyphPlacement: Equatable {
        var area: CGRect
        var upper: Bool
        var onRight: Bool
    }

    /// A number in -1...1 taken from the hash starting at `shift`: the small variation inside a composition.
    private static func jitter(_ hash: UInt64, _ shift: UInt64) -> CGFloat {
        CGFloat((hash >> shift) & 0xFF) / 127.5 - 1
    }

    /// The y of one ridge's outline at step `step` of 7 (the ridges are polylines, so their extremes are at the vertices).
    private static func ridgeY(layer: Int, step: Int, j2: CGFloat, j3: CGFloat, height H: CGFloat) -> CGFloat {
        let bases: [(CGFloat, CGFloat)] = [(0.46, 0.10), (0.36, 0.13), (0.25, 0.09)]
        let t = CGFloat(step) / 7
        let wave = sin(t * 5.2 + CGFloat(layer) * 1.7 + j2 * 2) * 0.5 + sin(t * 11 + CGFloat(layer) + j3) * 0.2
        return H * (bases[layer].0 + bases[layer].1 * wave)
    }

    static func glyphPlacement(hash: UInt64, composition: Int, width W: CGFloat, height H: CGFloat) -> GlyphPlacement? {
        let s = W / design, margin = 8 * s
        let j1 = jitter(hash, 8), j2 = jitter(hash, 48), j3 = jitter(hash, 56)
        let hashSide = (hash >> 5) & 1 == 1
        func above(_ y: CGFloat) -> GlyphPlacement { GlyphPlacement(area: CGRect(x: 0, y: y + margin, width: W, height: max(0, H - y - margin)), upper: true, onRight: hashSide) }
        func below(_ y: CGFloat) -> GlyphPlacement { GlyphPlacement(area: CGRect(x: 0, y: 0, width: W, height: max(0, y - margin)), upper: false, onRight: hashSide) }
        switch composition {
        case 0: // The sky above the sun.
            let r = W * (0.23 + 0.03 * j2)
            return above(H * (0.34 + 0.05 * j1) + r * 0.92 + r)
        case 3: // The sky above the outer arch (its apex plus half the stroke).
            let r = W * 0.40
            return above(H * (0.12 + 0.02 * j2) + r * 1.55 + W * 0.014)
        case 1: // Below the ring.
            return below(H * (0.58 + 0.04 * j3) - W * (0.31 + 0.03 * j1) - W * 0.025)
        case 7: // Below the lower of the two circles.
            return below(H * (0.58 + 0.04 * j3) - W * (0.27 + 0.03 * j1))
        case 5:
            // The ridges are filled down to the bottom edge, so there is nothing below the lowest one: the glyph goes to an upper
            // corner, on the side away from the moon, above the highest ridge.
            var top: CGFloat = 0
            for layer in 0..<3 { for step in 0...7 { top = max(top, ridgeY(layer: layer, step: step, j2: j2, j3: j3, height: H)) } }
            let moon = W * 0.075
            let mirrored = (hash >> 3) & 1 == 1
            let moonX = mirrored ? W - W * (0.64 + 0.14 * j1) : W * (0.64 + 0.14 * j1)
            let glyphOnRight = moonX < W / 2
            let y = top + margin
            let area = glyphOnRight ? CGRect(x: moonX + moon + margin, y: y, width: max(0, W - moonX - moon - margin), height: max(0, H - y))
                                    : CGRect(x: 0, y: y, width: max(0, moonX - moon - margin), height: max(0, H - y))
            return GlyphPlacement(area: area, upper: true, onRight: glyphOnRight)
        default: // Bands, dots and bars fill the poster: no glyph.
            return nil
        }
    }

    static func mixedHash(_ seed: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in seed.lowercased().utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        hash ^= hash >> 30; hash = hash &* 0xbf58476d1ce4e5b9
        hash ^= hash >> 27; hash = hash &* 0x94d049bb133111eb
        hash ^= hash >> 31
        return hash
    }

    public static func render(_ content: GeneratedPosterContent, width: Int = defaultWidth) -> CGImage? {
        let w = max(120, min(1200, width)), h = height(forWidth: w)
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let s = CGFloat(w) / design
        let W = CGFloat(w), H = CGFloat(h)
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.setAllowsFontSmoothing(false)
        context.setAllowsFontSubpixelPositioning(true)
        context.interpolationQuality = .high

        if let frame = content.frame, let image = frame.cgImage {
            // The ground covers the whole poster first; the picture is laid over it and fades out through an alpha
            // mask, so the transition is continuous.
            drawBlurredGround(image, in: context, width: W, height: H)
            // The picture is cut to the poster's shape from the middle, so it fills the width whatever the frame's shape.
            let pictureH = 610 * s
            drawBleedPicture(image, in: CGRect(x: 0, y: H - pictureH, width: W, height: pictureH), context: context)
        } else {
            let hash = mixedHash(content.seed)
            let style = style(forSeed: content.seed)
            let palette = Palette(index: style.palette, variant: hash)
            drawQuietGround(palette, composition: style.composition, hash: hash, title: content.title, in: context, width: W, height: H, scale: s)
        }
        return context.makeImage()
    }

    public static func pngData(_ content: GeneratedPosterContent, width: Int = defaultWidth) -> Data? {
        guard let image = render(content, width: width) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    // MARK: Ground

    private static func drawBlurredGround(_ image: CGImage, in context: CGContext, width: CGFloat, height: CGFloat) {
        // A 48 x 72 copy, filled to the poster's shape, blurred by three box passes, drawn back large: the blur is
        // plain arithmetic, so it is the same on every run.
        let sw = 48, sh = 72
        guard let small = CGContext(data: nil, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
        small.interpolationQuality = .high
        small.draw(image, in: aspectFill(imageSize: CGSize(width: image.width, height: image.height), into: CGRect(x: 0, y: 0, width: sw, height: sh)))
        if let base = small.data {
            let bytes = base.bindMemory(to: UInt8.self, capacity: sw * sh * 4)
            for _ in 0..<3 { boxBlur(bytes, width: sw, height: sh, radius: 3) }
        }
        if let blurred = small.makeImage() {
            context.saveGState()
            context.interpolationQuality = .high
            context.draw(blurred, in: CGRect(x: 0, y: 0, width: width, height: height))
            context.restoreGState()
        }
        // A flat darkening, so that the ground is calmer than the picture; the shade for the text comes later.
        context.setFillColor(CGColor(gray: 0, alpha: 0.58))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }

    /// A vertical gradient of black whose alpha follows a smoothstep from `from` (at `start`) to `to` (at `end`), written as
    /// many stops so that there is no visible kink; `start` and `end` are fractions of the height from the top.
    private static func smoothShade(from: CGFloat, to: CGFloat, top: CGFloat, bottom: CGFloat, black: Bool = true) -> CGGradient? {
        let steps = 24
        var colors: [CGColor] = [], locations: [CGFloat] = []
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let eased = t * t * (3 - 2 * t)
            colors.append(CGColor(gray: black ? 0 : 1, alpha: from + (to - from) * eased))
            locations.append(top + (bottom - top) * t)
        }
        return CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: colors as CFArray, locations: locations)
    }

    private static func boxBlur(_ p: UnsafeMutablePointer<UInt8>, width: Int, height: Int, radius: Int) {
        var temp = [UInt8](repeating: 0, count: width * height * 4)
        let span = radius * 2 + 1
        for y in 0..<height {
            for c in 0..<3 {
                var sum = 0
                for x in -radius...radius { sum += Int(p[(y * width + min(max(x, 0), width - 1)) * 4 + c]) }
                for x in 0..<width {
                    temp[(y * width + x) * 4 + c] = UInt8(sum / span)
                    sum += Int(p[(y * width + min(x + radius + 1, width - 1)) * 4 + c]) - Int(p[(y * width + max(x - radius, 0)) * 4 + c])
                }
            }
        }
        for x in 0..<width {
            for c in 0..<3 {
                var sum = 0
                for y in -radius...radius { sum += Int(temp[(min(max(y, 0), height - 1) * width + x) * 4 + c]) }
                for y in 0..<height {
                    p[(y * width + x) * 4 + c] = UInt8(sum / span)
                    sum += Int(temp[(min(y + radius + 1, height - 1) * width + x) * 4 + c]) - Int(temp[(max(y - radius, 0) * width + x) * 4 + c])
                }
            }
        }
    }

    // MARK: Title-only ground

    private static func drawQuietGround(_ palette: Palette, composition: Int, hash: UInt64, title: String, in context: CGContext,
                                        width W: CGFloat, height H: CGFloat, scale s: CGFloat) {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        if let gradient = CGGradient(colorsSpace: space, colors: [palette.top.cgColor, palette.bottom.cgColor] as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: H), end: CGPoint(x: W * 0.15, y: 0), options: [.drawsAfterEndLocation, .drawsBeforeStartLocation])
        }
        let ink = palette.accent
        let dark = palette.bottom
        let j1 = jitter(hash, 8), j2 = jitter(hash, 48), j3 = jitter(hash, 56)
        // The first character of the title, very faint and whole, drawn under the motif but only in the composition's clear area, bleeding
        // off the nearest edge and shrunk to fit; compositions that fill the poster get none. The side follows the hash (the ridges: the
        // side away from the moon).
        if let placement = glyphPlacement(hash: hash, composition: composition, width: W, height: H),
           placement.area.width > 0, placement.area.height > 0,
           let initial = title.first(where: { $0.isLetter || $0.isNumber }) {
            let font = self.font(size: 330 * s, weight: .bold, for: String(initial))
            let glyphLine = line(String(initial).uppercased(), font: font, color: NSColor(white: 1, alpha: 0.075), truncatingTo: .greatestFiniteMagnitude)
            let bounds = CTLineGetBoundsWithOptions(glyphLine, .useGlyphPathBounds)
            if bounds.width > 0, bounds.height > 0 {
                let area = placement.area
                let right = W * 0.94, left = W * 0.06
                let availableWidth = placement.onRight ? right - area.minX : area.maxX - left
                let k = min(1, area.height / (0.84 * bounds.height), availableWidth / bounds.width)
                let boxW = bounds.width * k, boxH = bounds.height * k
                let boxX = placement.onRight ? right - boxW : left
                let boxY = placement.upper ? H + boxH * 0.16 - boxH : -boxH * 0.16
                context.saveGState()
                context.clip(to: area)
                context.translateBy(x: boxX - bounds.minX * k, y: boxY - bounds.minY * k)
                context.scaleBy(x: k, y: k)
                context.textPosition = .zero
                CTLineDraw(glyphLine, context)
                context.restoreGState()
            }
        }
        context.saveGState()
        // Half of the posters mirror their motif, so two of one composition rarely look alike.
        if (hash >> 3) & 1 == 1 { context.translateBy(x: W, y: 0); context.scaleBy(x: -1, y: 1) }
        switch composition {
        case 0: // Sun over a horizon, with its reflection in thin lines.
            let horizon = H * (0.34 + 0.05 * j1)
            let r = W * (0.23 + 0.03 * j2)
            let c = CGPoint(x: W * (0.5 + 0.12 * j3), y: horizon + r * 0.92)
            context.setFillColor(ink.withAlphaComponent(0.78).cgColor)
            context.fillEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            context.setFillColor(dark.withAlphaComponent(0.88).cgColor)
            context.fill(CGRect(x: 0, y: 0, width: W, height: horizon))
            context.setFillColor(ink.withAlphaComponent(0.34).cgColor)
            for i in 0..<5 {
                let y = horizon - (14 + CGFloat(i) * 22) * s
                let half = r * (0.8 - CGFloat(i) * 0.14)
                context.fill(CGRect(x: c.x - half, y: y, width: 2 * half, height: 5 * s))
            }
        case 1: // A big ring with one dot on it.
            let r = W * (0.31 + 0.03 * j1)
            let c = CGPoint(x: W * (0.5 + 0.10 * j2), y: H * (0.58 + 0.04 * j3))
            context.setStrokeColor(ink.withAlphaComponent(0.55).cgColor)
            context.setLineWidth(W * 0.05)
            context.strokeEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            let angle = CGFloat.pi * (0.2 + 0.5 * (j1 + 1) / 2)
            let d = W * 0.055
            context.setFillColor(ink.withAlphaComponent(0.92).cgColor)
            context.fillEllipse(in: CGRect(x: c.x + r * cos(angle) - d, y: c.y + r * sin(angle) - d, width: 2 * d, height: 2 * d))
        case 2: // Three diagonal bands.
            context.translateBy(x: W / 2, y: H / 2)
            context.rotate(by: -.pi / 6 + j1 * 0.12)
            let bw = W * 0.17
            for (i, alpha) in [0.20, 0.34, 0.52].enumerated() {
                context.setFillColor(ink.withAlphaComponent(alpha).cgColor)
                context.fill(CGRect(x: (CGFloat(i) - 1.0) * bw * 1.55 - bw / 2 + j2 * 40 * s, y: -H, width: bw, height: 2 * H))
            }
        case 3: // Concentric arches from the bottom edge.
            let cx = W * (0.5 + 0.08 * j1)
            for i in 0..<4 {
                let r = W * (0.40 - CGFloat(i) * 0.085)
                let top = H * (0.12 + 0.02 * j2) + r * 1.55
                let path = CGMutablePath()
                path.move(to: CGPoint(x: cx - r, y: 0))
                path.addLine(to: CGPoint(x: cx - r, y: top - r))
                path.addArc(center: CGPoint(x: cx, y: top - r), radius: r, startAngle: .pi, endAngle: 0, clockwise: true)
                path.addLine(to: CGPoint(x: cx + r, y: 0))
                path.closeSubpath()
                if i == 3 {
                    context.setFillColor(ink.withAlphaComponent(0.62).cgColor)
                    context.addPath(path); context.fillPath()
                } else {
                    context.setStrokeColor(ink.withAlphaComponent(0.26 + 0.10 * CGFloat(i)).cgColor)
                    context.setLineWidth(W * 0.028)
                    context.addPath(path); context.strokePath()
                }
            }
        case 4: // A field of dots that grow towards the bottom.
            let columns = 9 + Int((hash >> 4) & 1)
            let pitch = W / CGFloat(columns)
            let rows = Int(H / pitch) + 1
            for row in 0..<rows {
                for column in 0..<columns {
                    let x = (CGFloat(column) + 0.5 + (row % 2 == 0 ? 0 : 0.5)) * pitch
                    let y = H - (CGFloat(row) + 0.5) * pitch
                    let grow = max(0, 1 - y / H * 1.25)   // 0 at the top, near 1 at the bottom
                    let r = pitch * (0.06 + 0.34 * pow(grow, 1.3))
                    context.setFillColor(ink.withAlphaComponent(0.60).cgColor)
                    context.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
                }
            }
        case 5: // Three ridges and a small moon.
            let moon = W * 0.075
            context.setFillColor(ink.withAlphaComponent(0.85).cgColor)
            context.fillEllipse(in: CGRect(x: W * (0.64 + 0.14 * j1) - moon, y: H * 0.70 - moon, width: 2 * moon, height: 2 * moon))
            let alphas: [Double] = [0.30, 0.46, 0.88]
            for index in 0..<3 {
                let path = CGMutablePath()
                path.move(to: CGPoint(x: 0, y: 0))
                let steps = 7
                for step in 0...steps {
                    path.addLine(to: CGPoint(x: CGFloat(step) / CGFloat(steps) * W, y: ridgeY(layer: index, step: step, j2: j2, j3: j3, height: H)))
                }
                path.addLine(to: CGPoint(x: W, y: 0)); path.closeSubpath()
                context.setFillColor((index == 2 ? dark : ink).withAlphaComponent(alphas[index]).cgColor)
                context.addPath(path); context.fillPath()
            }
        case 6: // A curtain of vertical bars.
            var x: CGFloat = 0
            var index = 0
            while x < W {
                let bar = W * (0.035 + 0.045 * CGFloat((hash >> UInt64(index * 3 % 40)) & 7) / 7)
                let alpha = 0.10 + 0.40 * CGFloat((hash >> UInt64(index * 5 % 50 + 2)) & 3) / 3
                context.setFillColor(ink.withAlphaComponent(alpha).cgColor)
                context.fill(CGRect(x: x, y: 0, width: bar, height: H))
                x += bar + W * 0.028
                index += 1
            }
        default: // Two overlapping circles.
            let r = W * (0.27 + 0.03 * j1)
            let gap = W * (0.20 + 0.04 * j2)
            let cy = H * (0.58 + 0.04 * j3)
            context.setFillColor(ink.withAlphaComponent(0.34).cgColor)
            context.fillEllipse(in: CGRect(x: W / 2 - gap - r, y: cy - r, width: 2 * r, height: 2 * r))
            context.fillEllipse(in: CGRect(x: W / 2 + gap - r, y: cy + r * 0.22 - r, width: 2 * r, height: 2 * r))
        }
        context.restoreGState()
        // A soft vignette keeps the corners calm.
        if let vignette = CGGradient(colorsSpace: space, colors: [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 0.38)] as CFArray, locations: [0, 1]) {
            context.drawRadialGradient(vignette, startCenter: CGPoint(x: W / 2, y: H * 0.55), startRadius: W * 0.45,
                                       endCenter: CGPoint(x: W / 2, y: H * 0.55), endRadius: H * 0.72, options: [.drawsAfterEndLocation])
        }
    }

    /// The frame cut to `rect` from the middle, drawn through a vertical alpha mask: opaque down to 40 % of the
    /// rect, then fading smoothly to nothing at its lower edge, so that the ground underneath takes over without an edge.
    private static func drawBleedPicture(_ image: CGImage, in rect: CGRect, context: CGContext) {
        let w = Int(rect.width.rounded()), h = Int(rect.height.rounded())
        guard w > 0, h > 0,
              let layer = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        layer.interpolationQuality = .high
        let local = CGRect(x: 0, y: 0, width: w, height: h)
        layer.draw(image, in: aspectFill(imageSize: CGSize(width: image.width, height: image.height), into: local))
        // Keep the picture where the mask is opaque: alpha 1 at the top, easing to 0 at the bottom.
        if let mask = smoothShade(from: 1, to: 0, top: 0.4, bottom: 1, black: false) {
            layer.setBlendMode(.destinationIn)
            // Above the start of the fade the mask is not drawn, so the picture stays opaque there.
            layer.drawLinearGradient(mask, start: CGPoint(x: 0, y: CGFloat(h)), end: CGPoint(x: 0, y: 0), options: [])
        }
        if let picture = layer.makeImage() {
            context.saveGState()
            context.interpolationQuality = .high
            context.draw(picture, in: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height))
            context.restoreGState()
        }
    }

    private static func aspectFill(imageSize: CGSize, into rect: CGRect) -> CGRect {
        let factor = max(rect.width / imageSize.width, rect.height / imageSize.height)
        let size = CGSize(width: imageSize.width * factor, height: imageSize.height * factor)
        return CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height)
    }

    static func font(size: CGFloat, weight: NSFont.Weight) -> CTFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        return CTFontCreateWithFontDescriptor(base.fontDescriptor as CTFontDescriptor, size, nil)
    }

    /// Han, kana and Hangul glyphs look smaller and lighter than Latin ones of the same point size, and the system
    /// font's fallback for them ignores the weight. A title with such characters is set in PingFang SC at a
    /// weight that matches the bold Latin text, and 12 % larger.
    static func font(size: CGFloat, weight: NSFont.Weight, for text: String) -> CTFont {
        guard containsCJK(text) else { return font(size: size, weight: weight) }
        let face = weight >= .bold ? "PingFangSC-Semibold" : "PingFangSC-Medium"
        let adjusted = size * 1.12
        if let named = CTFontCreateWithName(face as CFString, adjusted, nil) as CTFont?, (CTFontCopyFamilyName(named) as String).hasPrefix("PingFang") { return named }
        return font(size: adjusted, weight: weight)
    }

    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x2FA1F: return true
            default: return false
            }
        }
    }

    private static func line(_ text: String, font: CTFont, color: NSColor, truncatingTo width: CGFloat) -> CTLine {
        let attributed = NSAttributedString(string: text, attributes: [.font: font as Any, .foregroundColor: color])
        let line = CTLineCreateWithAttributedString(attributed)
        if width.isFinite, CTLineGetTypographicBounds(line, nil, nil, nil) > Double(width) {
            let token = CTLineCreateWithAttributedString(NSAttributedString(string: "\u{2026}", attributes: [.font: font as Any, .foregroundColor: color]))
            return CTLineCreateTruncatedLine(line, Double(width), .end, token) ?? line
        }
        return line
    }

    // MARK: Colour

    private struct Palette {
        var top: NSColor
        var bottom: NSColor
        var accent: NSColor

        /// Twelve calm palettes: (hue, saturation of the top, brightness of the top). Hues are spread round the wheel and the
        /// brightness varies, so that two neighbours differ in lightness as well as in colour; all stay dark enough to sit beside real
        /// posters.
        private static let table: [(CGFloat, CGFloat, CGFloat)] = [
            (0.60, 0.46, 0.42), (0.50, 0.50, 0.36), (0.74, 0.40, 0.46), (0.93, 0.46, 0.40), (0.04, 0.52, 0.44), (0.82, 0.36, 0.38),
            (0.36, 0.42, 0.34), (0.66, 0.50, 0.50), (0.57, 0.30, 0.46), (0.12, 0.54, 0.46), (0.25, 0.38, 0.32), (0.97, 0.30, 0.36),
        ]

        init(index: Int, variant: UInt64) {
            let entry = Palette.table[index % Palette.table.count]
            let shift = CGFloat((variant >> 12) % 5) / 100   // a little variety within one palette
            func wrapped(_ hue: CGFloat) -> CGFloat { hue.truncatingRemainder(dividingBy: 1) }   // a hue past 1 is not a colour
            let hue = wrapped(entry.0 + shift)
            top = NSColor(hue: hue, saturation: entry.1, brightness: entry.2, alpha: 1)
            bottom = NSColor(hue: wrapped(hue + 0.03), saturation: min(entry.1 + 0.12, 1), brightness: entry.2 * 0.38, alpha: 1)
            accent = NSColor(hue: wrapped(hue + 0.01), saturation: 0.30, brightness: 0.90, alpha: 0.95)
        }
    }
}
