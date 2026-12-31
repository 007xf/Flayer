import AppKit
import CoreImage

/// What the main window's ground is made from. A page never draws a background of its own: it says which picture the room shows
/// (`RoomStageModel`), and the ground of every page is that one picture.
enum RoomPicture: Equatable, Sendable {
    /// A wide picture: a film still, an episode still, or a frame of the file.
    case still
    /// Only a poster: its colours make the ground, and the poster itself stands sharp at the right.
    case poster
    /// Nothing at all (first launch, an empty library): the mark's dark grey with a little warmth.
    case none
}

/// The size the ground is made for. The picture is laid out from the content column, so a wider window shows a larger still and a
/// taller one shows more of its reflection.
/// What the system asks for so that text is easier to read. Reduce Transparency wins over Increase Contrast: it brings the darker shade too.
enum RoomReading: String, Codable, Sendable {
    case usual
    /// More of the film's dark colour under the text.
    case shaded
    /// The same, and out of focus there is no picture at all, only that colour.
    case solid

    static func of(reduceTransparency: Bool, increaseContrast: Bool) -> RoomReading { reduceTransparency ? .solid : (increaseContrast ? .shaded : .usual) }
    static var system: RoomReading { of(reduceTransparency: FlayerAccessibility.reduceTransparency, increaseContrast: FlayerAccessibility.increaseContrast) }
    /// How much stronger the shades are than the usual ones.
    var shade: CGFloat { self == .usual ? 1 : RoomPalette.groundShadeStrong / RoomPalette.groundShade }
}

struct RoomGeometry: Equatable, Sendable {
    var size: CGSize
    /// Where the content column begins: the sidebar's width, 0 while the sidebar is hidden.
    var contentX: CGFloat
    var scale: CGFloat = 2
    /// The window follows the system's dark appearance; in light the ground is a little brighter, with the same white text.
    var dark = true
    var reading = RoomReading.usual

    var contentWidth: CGFloat { max(size.width - contentX, 1) }
    /// The still keeps 16:9 and is as wide as the content column.
    var stillHeight: CGFloat { contentWidth * 9 / 16 }

    /// The geometry the pictures are made for: whole points and at least one point each way, so that a resize by a fraction makes nothing new.
    var rounded: RoomGeometry {
        var next = self
        next.size = CGSize(width: max(size.width.rounded(), 1), height: max(size.height.rounded(), 1))
        next.contentX = min(max(contentX.rounded(), 0), next.size.width - 1)
        return next
    }
}

/// The finished pictures of one ground. Moving between the two states costs nothing: both are ready.
struct RoomGround: @unchecked Sendable {
    /// Out of focus: for pages that are read (settings, search results, walls of posters) and for the launch.
    let soft: CGImage
    /// The still in focus, running into its own reflection.
    let clear: CGImage
    let ink: RoomInk
    let geometry: RoomGeometry
    let kind: RoomPicture
    /// How much more of the ink a page with a list needs at its head, where buttons stand on the clear still at the right; 0 for most films.
    var head: CGFloat = 0

    /// What it takes in memory.
    var bytes: Int { soft.bytesPerRow * soft.height + clear.bytesPerRow * clear.height }
}

/// The colour of the room, taken from the lower left of the picture and pulled dark: the ground under the text, and the tint of
/// everything made of glass.
struct RoomInk: Equatable, Sendable {
    var hue: CGFloat
    var saturation: CGFloat
    var dark: Bool

    /// The mark's dark grey with a little warmth: the ink of a room without a picture.
    static func empty(dark: Bool) -> RoomInk { RoomInk(hue: 0.055, saturation: 0.22, dark: dark) }

    var brightness: CGFloat { dark ? 0.11 : 0.18 }
    var color: NSColor { NSColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1) }
    /// Switches and sliders take the film's hue too, light enough to tell on from off.
    var tint: NSColor { NSColor(hue: hue, saturation: 0.58, brightness: 0.82, alpha: 1) }

    init(hue: CGFloat, saturation: CGFloat, dark: Bool) {
        self.hue = hue
        self.saturation = saturation
        self.dark = dark
    }

    init(red: CGFloat, green: CGFloat, blue: CGFloat, dark: Bool) {
        let colour = NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
        hue = colour.hueComponent
        saturation = min(max(colour.saturationComponent, 0.30) * 1.15, 0.62)
        self.dark = dark
    }
}

/// Makes the grounds. Pure work on pictures, off the main actor; the numbers are the approved sample's.
enum RoomGroundMaker {
    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    /// One context for every ground (thread-safe, expensive to make).
    nonisolated(unsafe) private static let context = CIContext(options: [.workingColorSpace: space, .outputColorSpace: space, .cacheIntermediates: false])

    // MARK: The numbers

    /// Blur of the reflection and of the soft state, in points of a 1180-point window.
    static let softSigma: CGFloat = 58
    static let softSaturation: CGFloat = 1.35
    static func softLight(dark: Bool) -> CGFloat { dark ? 0.62 : 0.78 }
    /// The mirror image under the sidebar is out of focus, the more so the further left.
    static let mirrorSigmas: (near: CGFloat, far: CGFloat) = (10, 40)

    // MARK: Making

    static func make(picture: CGImage?, kind: RoomPicture, geometry: RoomGeometry) -> RoomGround? {
        let g = geometry.rounded
        switch (kind, picture) {
        case (.still, let picture?): return still(picture, g)
        case (.poster, let picture?): return poster(picture, g)
        default: return empty(g)
        }
    }

    static func ink(of picture: CGImage, dark: Bool) -> RoomInk {
        let image = CIImage(cgImage: picture), e = image.extent
        let part = CGRect(x: 0, y: 0, width: e.width * 0.45, height: e.height * 0.55)
        guard let average = CIFilter(name: "CIAreaAverage", parameters: [kCIInputImageKey: image, kCIInputExtentKey: CIVector(cgRect: part)])?.outputImage else {
            return .empty(dark: dark)
        }
        var p = [UInt8](repeating: 0, count: 4)
        context.render(average, toBitmap: &p, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: space)
        return RoomInk(red: CGFloat(p[0]) / 255, green: CGFloat(p[1]) / 255, blue: CGFloat(p[2]) / 255, dark: dark)
    }

    private static func still(_ picture: CGImage, _ g: RoomGeometry) -> RoomGround? {
        let ink = ink(of: picture, dark: g.dark)
        let source = CIImage(cgImage: picture)
        // The soft state is a colour field: half a pixel per point is plenty, and it is stretched smoothly.
        let half = canvas(source, g, scale: 0.5, sigma: softSigma, coloured: true)
        let softBase = g.reading == .solid ? field(g, scale: 0.5, ink: ink)
            : calmed(shaded(half, g, scale: 0.5, ink: ink, sharp: false), g, scale: 0.5, ink: ink, sidebarOnly: false)
        // The clear state, back to front: the reflection, the still with its mirror image, and the shade the text stands on.
        let s = g.scale
        let up = CGAffineTransform(scaleX: s / 0.5, y: s / 0.5)
        let all = pixels(g, s)
        var sharp = canvas(source, g, scale: s)
        let edge = g.contentX / g.size.width
        if g.contentX > 0 {
            let near = canvas(source, g, scale: 1, sigma: mirrorSigmas.near).transformed(by: CGAffineTransform(scaleX: s, y: s))
            let far = canvas(source, g, scale: 0.5, sigma: mirrorSigmas.far).transformed(by: up)
            // Out of focus over the whole sidebar, and in focus a little way into the content column.
            sharp = blend(near, over: sharp, mask: across([(1, 0), (1, edge * 0.875), (0, edge * 1.475)], all))
            sharp = blend(far, over: sharp, mask: across([(1, 0), (1, edge * 0.74), (0, edge * 1.285)], all))
        }
        let reflection = half.transformed(by: up).cropped(to: all)
        let fade = down([(1, 0), (1, 0.50), (0.78, 0.64), (0.36, 0.80), (0.10, 0.92), (0, 1)], all, height: g.stillHeight * s)
        let clearBase = calmed(readable(shaded(blend(sharp, over: reflection, mask: fade), g, scale: s, ink: ink, sharp: true), g, scale: s, ink: ink),
                               g, scale: s, ink: ink, sidebarOnly: true)
        return finish(soft: softBase, clear: clearBase, ink: ink, g, .still)
    }

    /// Only a poster: its own colours, far out of focus, fill the window; the poster stands sharp at the right, above the shelf.
    private static func poster(_ picture: CGImage, _ g: RoomGeometry) -> RoomGround? {
        let ink = ink(of: picture, dark: g.dark)
        let source = CIImage(cgImage: picture), e = source.extent
        let k: CGFloat = 0.5, all = pixels(g, k)
        // Filled by width and laid on its middle: a poster's middle holds its colours, its ends hold lettering.
        let fill = max(all.width / e.width, all.height / e.height)
        // Carried on past its edges first: scaled to a size between two pixels, its rim would let the window's black through.
        var field = source.clampedToExtent().transformed(by: CGAffineTransform(translationX: -e.midX, y: -e.midY)).transformed(by: CGAffineTransform(scaleX: fill, y: fill))
        field = field.transformed(by: CGAffineTransform(translationX: all.midX, y: all.midY)).cropped(to: all)
        field = coloured(field.clampedToExtent().applyingGaussianBlur(sigma: softSigma * 1.6 * k).cropped(to: all), dark: g.dark)
        let soft = g.reading == .solid ? Self.field(g, scale: k, ink: ink)
            : calmed(shaded(field, g, scale: k, ink: ink, sharp: false), g, scale: k, ink: ink, sidebarOnly: false)
        let s = g.scale, big = pixels(g, s)
        var clear = shaded(field.clampedToExtent().transformed(by: CGAffineTransform(scaleX: s / k, y: s / k)).cropped(to: big), g, scale: s, ink: ink, sharp: true)
        clear = calmed(readable(clear, g, scale: s, ink: ink), g, scale: s, ink: ink, sidebarOnly: true)
        if let frame = posterFrame(g), let art = rounded(picture, size: frame.size, scale: s) {
            let place = CGAffineTransform(translationX: frame.minX * s, y: (g.size.height - frame.maxY) * s)
            let shade = art.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                                                                         "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.55)])
                .transformed(by: place.translatedBy(x: 0, y: -14 * s)).applyingGaussianBlur(sigma: 22 * s)
            clear = art.transformed(by: place).composited(over: shade.composited(over: clear)).cropped(to: big)
        }
        return finish(soft: soft, clear: clear, ink: ink, g, .poster)
    }

    /// Where the sharp poster stands (top-left origin): right of the text, between the top row and the shelf; nil when there is no room.
    static func posterFrame(_ g: RoomGeometry) -> CGRect? {
        let band = g.size.width >= RoomLayout.wideFrom ? RoomMetrics.shelfBandWide : RoomMetrics.shelfBand
        let top: CGFloat = 84, bottom = g.size.height - band - 28
        let height = min(bottom - top, g.contentWidth * 0.52, 640)
        guard height >= 180, g.contentWidth >= 620 else { return nil }
        let width = (height * 2 / 3).rounded()
        return CGRect(x: g.size.width - width - max(56, g.contentWidth * 0.07), y: (top + (bottom - top - height) / 2).rounded(), width: width, height: height.rounded())
    }

    /// How much room the words have before that poster begins; nil when none stands there.
    static func widthBesidePoster(_ frame: RoomLayout.Frame) -> CGFloat? {
        posterFrame(RoomGeometry(size: frame.size, contentX: frame.contentX)).map { $0.minX - frame.lead - RoomMetrics.beamLead }
    }

    private static func empty(_ g: RoomGeometry) -> RoomGround? {
        let ink = RoomInk.empty(dark: g.dark), all = pixels(g, 0.5)
        guard let c = CGContext(data: nil, width: Int(all.width), height: Int(all.height), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let lift: CGFloat = g.dark ? 1 : 1.5
        c.setFillColor(NSColor(srgbRed: 0.086 * lift, green: 0.082 * lift, blue: 0.086 * lift, alpha: 1).cgColor)
        c.fill(all)
        // A lamp far off to the upper right, in the mark's own warm colour.
        let warm = NSColor(srgbRed: 0.42, green: 0.20, blue: 0.11, alpha: 1)
        let stops = [warm.withAlphaComponent(0.62).cgColor, warm.withAlphaComponent(0.24).cgColor, warm.withAlphaComponent(0).cgColor] as CFArray
        if let glow = CGGradient(colorsSpace: space, colors: stops, locations: [0, 0.42, 1]) {
            let at = CGPoint(x: all.width * 0.80, y: all.height * 0.96)
            c.drawRadialGradient(glow, startCenter: at, startRadius: 0, endCenter: at, endRadius: all.width * 0.72, options: [.drawsAfterEndLocation])
        }
        guard let picture = c.makeImage() else { return nil }
        let image = shaded(CIImage(cgImage: picture), g, scale: 0.5, ink: ink, sharp: true, strength: 0.55)
        return finish(soft: image, clear: image, ink: ink, g, .none)
    }

    // MARK: Pieces

    private static func pixels(_ g: RoomGeometry, _ scale: CGFloat) -> CGRect {
        CGRect(x: 0, y: 0, width: (g.size.width * scale).rounded(.up), height: (g.size.height * scale).rounded(.up))
    }

    /// The still over the content column, its mirror image under the sidebar, and the reflection of both below: one picture as large as
    /// the window. `sigma` puts it out of focus, with the edges carried on so that no dark rim comes in.
    private static func canvas(_ source: CIImage, _ g: RoomGeometry, scale k: CGFloat, sigma: CGFloat = 0, coloured: Bool = false) -> CIImage {
        // Whole pixels: where two pieces met between two pixels, a dark line showed.
        let all = pixels(g, k), e = source.extent, x = (g.contentX * k).rounded(), w = all.width - x, h = max((g.stillHeight * k).rounded(), 1)
        // Fill 16:9 whatever the picture's own shape: cut equally at both sides, or above and below.
        let fill = max(w / e.width, h / e.height)
        let placed = source.clampedToExtent().transformed(by: CGAffineTransform(translationX: -e.midX, y: -e.midY)).transformed(by: CGAffineTransform(scaleX: fill, y: fill))
            .transformed(by: CGAffineTransform(translationX: w / 2, y: h / 2)).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        let top = all.height - h
        let right = placed.transformed(by: CGAffineTransform(translationX: x, y: 0))
        let left = placed.transformed(by: CGAffineTransform(scaleX: -1, y: 1)).transformed(by: CGAffineTransform(translationX: x, y: 0))
        let row = right.composited(over: left)
        let upper = row.transformed(by: CGAffineTransform(translationX: 0, y: top))
        // In a tall window the reflection is reflected again, so that the ground never runs out of picture.
        var all2 = upper
        var y = top, flipped = true
        while y > 0.5 {
            let piece = flipped ? row.transformed(by: CGAffineTransform(scaleX: 1, y: -1)).transformed(by: CGAffineTransform(translationX: 0, y: y))
                                : row.transformed(by: CGAffineTransform(translationX: 0, y: y - h))
            all2 = all2.composited(over: piece)
            y -= h; flipped.toggle()
        }
        var o = all2.cropped(to: all)
        if sigma > 0 {
            // A larger window is blurred by the same share of its width.
            let share = max(g.size.width / 1180, 0.6)
            o = o.clampedToExtent().applyingGaussianBlur(sigma: sigma * k * share).cropped(to: all)
        }
        return coloured ? Self.coloured(o, dark: g.dark) : o
    }

    private static func coloured(_ image: CIImage, dark: Bool) -> CIImage {
        let m = softLight(dark: dark)
        return image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: softSaturation])
            .applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: m, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: m, z: 0, w: 0),
                                                          "inputBVector": CIVector(x: 0, y: 0, z: m, w: 0)])
    }

    /// The shade the text stands on: the ink from the left, and a little from above and below.
    private static func shaded(_ image: CIImage, _ g: RoomGeometry, scale: CGFloat, ink: RoomInk, sharp: Bool, strength: CGFloat = 1) -> CIImage {
        let all = pixels(g, scale)
        let colour = CIImage(color: CIColor(cgColor: ink.color.usingColorSpace(.sRGB)?.cgColor ?? CGColor(gray: 0, alpha: 1))).cropped(to: all)
        // The text column has a width of its own, so in a wide window the shade ends where the text does and the still stays bright.
        let end = textEnd(g)
        let k = RoomPalette.groundShade * g.reading.shade
        let side = product(across([(k, 0), (0.9375 * k, 0.25 * end), (0.825 * k, 0.375 * end), (0.625 * k, 0.583 * end), (0, end)], all),
                           down([(0.94, 0), (1, 0.30), (1, 0.52), (0.35, 0.78), (0.35, 1)], all, height: all.height))
        let ends = down([(0.26, 0), (0, 0.18), (0, 0.26), (g.dark ? 0.44 : 0.26, 0.60), (g.dark ? 0.58 : 0.34, 1)], all, height: all.height)
        var o = blend(colour, over: image, mask: faded(side, strength))
        o = blend(colour, over: o, mask: faded(ends, strength))
        if !sharp { o = blend(colour, over: o, mask: CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: g.dark ? 0.42 : 0.34)).cropped(to: all)) }
        return o.cropped(to: all)
    }

    /// Out of focus with Reduce Transparency: the film's colour alone, a little lighter towards the upper right.
    private static func field(_ g: RoomGeometry, scale: CGFloat, ink: RoomInk) -> CIImage {
        let all = pixels(g, scale)
        func plain(_ colour: NSColor) -> CIImage { CIImage(color: CIColor(cgColor: colour.usingColorSpace(.sRGB)?.cgColor ?? CGColor(gray: 0, alpha: 1))).cropped(to: all) }
        return blend(plain(ink.solid), over: plain(ink.color), mask: product(across([(0, 0.25), (0.7, 1)], all), down([(1, 0), (0, 1)], all, height: all.height))).cropped(to: all)
    }

    /// The shade is made for the usual film. Where a still is so bright that white text on it would not reach 4.5 : 1, the text's own column
    /// gets as much more of the ink as it needs, and nothing else changes; every other film stays exactly as it is.
    private static func readable(_ image: CIImage, _ g: RoomGeometry, scale s: CGFloat, ink: RoomInk) -> CIImage {
        let frame = RoomLayout.frame(windowSize: g.size, sidebarWidth: max(g.contentX, FlayerMetrics.homeSidebarWidth), sidebarHidden: g.contentX == 0)
        let right = min((g.contentX + frame.margin + frame.overviewWidth + 12) / g.size.width, 1)
        let end = min(right + 0.16, 1.2)
        // Less at the left, where the ink is strong already.
        let stops: [(at: CGFloat, share: CGFloat)] = [(0, 0.35), (right * 0.5, 0.65), (right, 1)]
        func share(_ x: CGFloat) -> CGFloat {
            for (a, b) in zip(stops, stops.dropFirst()) where x <= b.at { return a.share + (b.share - a.share) * (x - a.at) / max(b.at - a.at, 0.0001) }
            return 1
        }
        // Looked at in small, a little out of focus: a single bright dot does not make a line hard to read.
        let q: CGFloat = 0.25, small = CGRect(x: 0, y: 0, width: (g.size.width * q).rounded(.down), height: (g.size.height * q).rounded(.down))
        let look = image.clampedToExtent().applyingGaussianBlur(sigma: 2.5 * s).transformed(by: CGAffineTransform(scaleX: q / s, y: q / s)).cropped(to: small)
        guard let bitmap = bitmap(look), let data = bitmap.dataProvider?.data as Data? else { return image }
        let base = ink.color.usingColorSpace(.sRGB) ?? .black
        let c = [base.redComponent, base.greenComponent, base.blueComponent]
        var need: CGFloat = 0
        // The large bold title may stand on a lighter ground (3 : 1) than the lines under it.
        let foot = max(g.size.height - frame.shelfBand - RoomMetrics.heroShelfGap, 0), high = max(foot - textBlock, 0), lines = max(foot - lineBlock, 0)
        let top = Int(high * q), bottom = Int(foot * q)
        for x in 0..<min(bitmap.width, Int(right * small.width)) {
            let part = share((CGFloat(x) + 0.5) / small.width)
            for y in top..<max(min(bottom, bitmap.height), top) {
                let i = y * bitmap.bytesPerRow + x * 4
                let p = [CGFloat(data[i + 2]) / 255, CGFloat(data[i + 1]) / 255, CGFloat(data[i]) / 255]
                while need < 0.98, luminance(p, c, need * part) > (CGFloat(y) < lines * q ? titleLimit : textLimit) { need += 0.01 }
            }
        }
        guard need > 0 else { return image }
        let all = pixels(g, s), colour = CIImage(color: CIColor(cgColor: base.cgColor)).cropped(to: all)
        let mask = across(stops.map { ($0.share * need, $0.at) } + [(end >= 1 ? need * (end - 1) / (end - right) : 0, min(end, 1))], all)
        // The picture above the text keeps most of its light.
        let above = down([(0.4, 0), (1, high / g.size.height), (1, 1)], all, height: all.height)
        return blend(colour, over: image, mask: product(mask, above)).cropped(to: all)
    }

    /// The quietest text (white at 76 to 80 %: words that are not chosen, small headings, captions) reaches 4.5 : 1 where it is read: anywhere on the ground out of focus,
    /// and in the sidebar on the clear one. As in `readable`, only a picture that is too bright for it changes.
    private static func calmed(_ image: CIImage, _ g: RoomGeometry, scale s: CGFloat, ink: RoomInk, sidebarOnly: Bool) -> CIImage {
        guard !sidebarOnly || g.contentX > 0 else { return image }
        let q: CGFloat = 0.125, small = CGRect(x: 0, y: 0, width: max((g.size.width * q).rounded(.down), 1), height: max((g.size.height * q).rounded(.down), 1))
        let look = image.clampedToExtent().applyingGaussianBlur(sigma: 4 * s).transformed(by: CGAffineTransform(scaleX: q / s, y: q / s)).cropped(to: small)
        guard let bitmap = bitmap(look), let data = bitmap.dataProvider?.data as Data? else { return image }
        let base = ink.color.usingColorSpace(.sRGB) ?? .black
        let c = [base.redComponent, base.greenComponent, base.blueComponent]
        let columns = sidebarOnly ? Int(g.contentX * q) : bitmap.width
        var need: CGFloat = 0
        for y in Int(RoomMetrics.scrollFadeEnd * q)..<max(bitmap.height, Int(RoomMetrics.scrollFadeEnd * q)) {
            for x in 0..<min(columns, bitmap.width) {
                let i = y * bitmap.bytesPerRow + x * 4
                let p = [CGFloat(data[i + 2]) / 255, CGFloat(data[i + 1]) / 255, CGFloat(data[i]) / 255]
                while need < 0.98, luminance(p, c, need) > quietLimit { need += 0.01 }
            }
        }
        guard need > 0 else { return image }
        let all = pixels(g, s), colour = CIImage(color: CIColor(cgColor: base.cgColor)).cropped(to: all), edge = g.contentX / g.size.width
        let mask = sidebarOnly ? across([(need, 0), (need, edge), (0, min(edge * 1.45, 1))], all)
                               : CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: need)).cropped(to: all)
        return blend(colour, over: image, mask: mask).cropped(to: all)
    }

    /// Beside the heading of a page with a list the buttons stand right of its shade, on the still in focus. As in `readable` and `calmed`, only a
    /// picture that is too bright for the quietest text there gives way; the shade is drawn with the list's own, so every other page keeps its still.
    private static func head(of clear: CGImage, _ g: RoomGeometry, ink: RoomInk) -> CGFloat {
        let q: CGFloat = 0.125, s = CGFloat(clear.width) / g.size.width
        let small = CGRect(x: 0, y: 0, width: max((g.size.width * q).rounded(.down), 1), height: max((g.size.height * q).rounded(.down), 1))
        let look = CIImage(cgImage: clear).clampedToExtent().applyingGaussianBlur(sigma: 4 * s).transformed(by: CGAffineTransform(scaleX: q / s, y: q / s)).cropped(to: small)
        guard let bitmap = bitmap(look), let data = bitmap.dataProvider?.data as Data? else { return 0 }
        let base = ink.color.usingColorSpace(.sRGB) ?? .black
        let c = [base.redComponent, base.greenComponent, base.blueComponent]
        var need: CGFloat = 0
        for x in min(Int(g.contentX * q), bitmap.width)..<bitmap.width {
            let list = listShade(at: (CGFloat(x) + 0.5) / small.width) * g.reading.shade
            for y in min(Int(RoomMetrics.scrollFadeEnd * q), bitmap.height)..<min(Int((RoomMetrics.headEnd * q).rounded(.up)), bitmap.height) {
                let i = y * bitmap.bytesPerRow + x * 4
                let p = [CGFloat(data[i + 2]) / 255, CGFloat(data[i + 1]) / 255, CGFloat(data[i]) / 255]
                while need < 0.98, luminance(p, c, 1 - (1 - list) * (1 - need)) > quietLimit { need += 0.01 }
            }
        }
        return need
    }

    /// The shade of a list at a share of the window's width.
    static func listShade(at x: CGFloat) -> CGFloat {
        let stops = RoomPalette.listShade
        for (a, b) in zip(stops, stops.dropFirst()) where x <= b.at { return a.alpha + (b.alpha - a.alpha) * max(x - a.at, 0) / (b.at - a.at) }
        return stops.last?.alpha ?? 0
    }

    /// The tallest group of title, line, overview and buttons, and the part of it under the title.
    private static let textBlock: CGFloat = 260
    private static let lineBlock: CGFloat = 190

    /// White at 90 % on this is 4.5 : 1, with a little to spare for the rounding of the bitmap; and white at 76 % (a word that is not chosen).
    private static let textLimit: CGFloat = 0.148
    private static let quietLimit: CGFloat = 0.112
    private static let titleLimit: CGFloat = 0.28

    /// Relative luminance (WCAG) of a pixel under `share` of the ink.
    private static func luminance(_ pixel: [CGFloat], _ ink: [CGFloat], _ share: CGFloat) -> CGFloat {
        func linear(_ i: Int) -> CGFloat {
            let v = pixel[i] * (1 - share) + ink[i] * share
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(0) + 0.7152 * linear(1) + 0.0722 * linear(2)
    }

    /// Where the shade under the text ends, as a share of the window's width: 72 % in a window of 1180 points.
    static func textEnd(_ g: RoomGeometry) -> CGFloat {
        let end = (g.contentX + max(634, g.contentWidth * 0.52)) / g.size.width
        return min(max(end, 0.46), 1)
    }

    private static func blend(_ top: CIImage, over bottom: CIImage, mask: CIImage) -> CIImage {
        top.applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: bottom, kCIInputMaskImageKey: mask])
    }

    /// Two masks as one.
    private static func product(_ a: CIImage, _ b: CIImage) -> CIImage { a.applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: b]) }

    private static func faded(_ mask: CIImage, _ k: CGFloat) -> CIImage {
        k >= 1 ? mask : mask.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: k)])
    }

    /// A mask that changes from left to right, as wide as `all`.
    private static func across(_ stops: [(CGFloat, CGFloat)], _ all: CGRect) -> CIImage {
        guard let strip = strip(stops) else { return CIImage(color: .clear).cropped(to: all) }
        let image = CIImage(cgImage: strip).clampedToExtent()
        return image.transformed(by: CGAffineTransform(scaleX: all.width / CGFloat(strip.width), y: all.height)).cropped(to: all)
    }

    /// A mask that changes from the top down over `height` pixels and keeps its last value below that.
    private static func down(_ stops: [(CGFloat, CGFloat)], _ all: CGRect, height: CGFloat) -> CIImage {
        guard let strip = strip(stops) else { return CIImage(color: .clear).cropped(to: all) }
        let k = height / CGFloat(strip.width)
        // A quarter turn clockwise: the strip's left end is the top.
        let turned = CIImage(cgImage: strip).clampedToExtent().transformed(by: CGAffineTransform(a: 0, b: -k, c: all.width, d: 0, tx: 0, ty: all.height))
        return turned.cropped(to: all)
    }

    /// The stops drawn into a strip one pixel high, black with the stop's alpha.
    private static func strip(_ stops: [(CGFloat, CGFloat)]) -> CGImage? {
        let width = 1024
        guard let c = CGContext(data: nil, width: width, height: 1, bitsPerComponent: 16, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
              let gradient = CGGradient(colorsSpace: space, colors: stops.map { CGColor(srgbRed: 0, green: 0, blue: 0, alpha: $0.0) } as CFArray,
                                        locations: stops.map { min(max($0.1, 0), 1) }) else { return nil }
        c.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        return c.makeImage()
    }

    /// The poster cut to its rounded shape at the size it is drawn.
    private static func rounded(_ picture: CGImage, size: CGSize, scale: CGFloat) -> CIImage? {
        let w = Int(size.width * scale), h = Int(size.height * scale)
        guard w > 0, h > 0, let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let box = CGRect(x: 0, y: 0, width: w, height: h)
        c.addPath(CGPath(roundedRect: box, cornerWidth: 10 * scale, cornerHeight: 10 * scale, transform: nil))
        c.clip()
        c.interpolationQuality = .high
        let fill = max(box.width / CGFloat(picture.width), box.height / CGFloat(picture.height))
        let drawn = CGSize(width: CGFloat(picture.width) * fill, height: CGFloat(picture.height) * fill)
        c.draw(picture, in: CGRect(x: box.midX - drawn.width / 2, y: box.midY - drawn.height / 2, width: drawn.width, height: drawn.height))
        return c.makeImage().map { CIImage(cgImage: $0) }
    }

    /// Both pictures drawn into bitmaps the layers can take as they are: nothing is decoded on the first frame.
    private static func finish(soft: CIImage, clear: CIImage, ink: RoomInk, _ g: RoomGeometry, _ kind: RoomPicture) -> RoomGround? {
        guard let a = bitmap(soft), let b = bitmap(clear) else { return nil }
        return RoomGround(soft: a, clear: b, ink: ink, geometry: g, kind: kind, head: head(of: b, g, ink: ink))
    }

    private static func bitmap(_ image: CIImage) -> CGImage? {
        let e = image.extent.integral
        guard e.width > 0, e.height > 0, !e.isInfinite,
              let c = CGContext(data: nil, width: Int(e.width), height: Int(e.height), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue), let data = c.data else { return nil }
        context.render(image, toBitmap: data, rowBytes: c.bytesPerRow, bounds: e, format: .BGRA8, colorSpace: space)
        return c.makeImage()
    }
}
