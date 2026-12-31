import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The ground under the pages: white text must be readable on it whatever the film looks like, and it must fill every window.
@Suite("The ground of the room")
struct RoomGroundTests {
    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    private static func picture(_ width: Int = 640, _ height: Int = 360, _ colour: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let c = colour(x, y), i = (y * width + x) * 4
            bytes[i] = c.0; bytes[i + 1] = c.1; bytes[i + 2] = c.2
        } }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent))
    }

    /// The bright pictures: all white, all yellow, and hard black-and-white noise in blocks.
    private static func brightPictures() throws -> [(String, CGImage)] {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        var blocks = [Bool]()
        for _ in 0..<(40 * 23) { state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; blocks.append(state >> 40 & 3 != 0) }
        return [("white", try picture { _, _ in (255, 255, 255) }), ("yellow", try picture { _, _ in (255, 235, 0) }),
                ("noise", try picture { x, y in blocks[y / 16 * 40 + x / 16] ? (255, 255, 255) : (0, 0, 0) })]
    }

    /// The bitmap, one pixel per point.
    private struct Pixels {
        let width: Int, height: Int
        private var bytes: [UInt8]
        init(_ image: CGImage, size: CGSize) throws {
            width = Int(size.width); height = Int(size.height)
            bytes = [UInt8](repeating: 0, count: width * height * 4)
            let w = width, h = height
            try bytes.withUnsafeMutableBytes { raw in
                let c = try #require(CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: RoomGroundTests.space,
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        /// Relative luminance (WCAG) at a point from the upper left.
        func luminance(_ x: Int, _ y: Int) -> Double {
            let i = (y * width + x) * 4
            func linear(_ v: UInt8) -> Double { let c = Double(v) / 255; return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(bytes[i]) + 0.7152 * linear(bytes[i + 1]) + 0.0722 * linear(bytes[i + 2])
        }
        func alpha(_ x: Int, _ y: Int) -> UInt8 { bytes[(y * width + x) * 4 + 3] }
        func red(_ x: Int, _ y: Int) -> Double { Double(bytes[(y * width + x) * 4]) / 255 }
        /// White at `share` laid over the pixel, against the pixel; `plate`: the white of a button's fill between the two.
        func contrast(ofWhite share: Double, plate: Double = 0, _ x: Int, _ y: Int) -> Double {
            let i = (y * width + x) * 4
            func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            func light(_ share: Double) -> Double {
                func over(_ k: Int) -> Double { let c = Double(bytes[i + k]) / 255, below = plate + (1 - plate) * c; return linear(share + (1 - share) * below) }
                return 0.2126 * over(0) + 0.7152 * over(1) + 0.0722 * over(2)
            }
            return (light(share) + 0.05) / (light(0) + 0.05)
        }
    }

    @Test func whiteTextIsReadableOnTheBrightestFilms() throws {
        // The shelf of a wide window is higher, and the words stand higher with it.
        for size in [CGSize(width: 1180, height: 760), CGSize(width: 1600, height: 1000)] { try expectReadable(size) }
    }

    private func expectReadable(_ size: CGSize) throws {
        let frame = RoomLayout.frame(windowSize: size), foot = size.height - frame.shelfBand - RoomMetrics.heroShelfGap
        for (name, picture) in try Self.brightPictures() {
            for dark in [true, false] {
                let ground = try #require(RoomGroundMaker.make(picture: picture, kind: .still, geometry: RoomGeometry(size: size, contentX: frame.contentX, scale: 1, dark: dark)))
                for (state, image) in [("clear", ground.clear), ("soft", ground.soft)] {
                    let pixels = try Pixels(image, size: size)
                    // The sidebar, and the column of the title, the line under it and the overview.
                    let places = [CGRect(x: 18, y: 60, width: frame.contentX - 36, height: size.height - 100), CGRect(x: frame.lead, y: foot - 186, width: frame.overviewWidth, height: 186)]
                    for place in places {
                        var worst = 21.0
                        for y in stride(from: Int(place.minY), to: Int(place.maxY), by: 6) { for x in stride(from: Int(place.minX), to: Int(place.maxX), by: 6) {
                            worst = min(worst, 1.05 / (pixels.luminance(x, y) + 0.05))
                        } }
                        #expect(worst >= 4.5, "\(size), \(name), \(state), dark \(dark), \(place): \(worst)")
                    }
                }
            }
        }
    }

    /// Out of focus, a word that is not chosen (white at 76 %) stands anywhere on the page, also in the small sizes.
    @Test func aWordThatIsNotChosenIsReadableOnEveryPageOutOfFocus() throws {
        // The walls stand on this ground in every width of the window; a narrow one has no sidebar, so its words stand on other places of the picture.
        for size in [CGSize(width: 520, height: 720), CGSize(width: 640, height: 400), CGSize(width: 640, height: 720), CGSize(width: 700, height: 560), CGSize(width: 700, height: 720), CGSize(width: 1180, height: 760), CGSize(width: 1500, height: 940)] {
            try expectWordsAreReadable(size)
        }
    }

    private func expectWordsAreReadable(_ size: CGSize) throws {
        let frame = RoomLayout.frame(windowSize: size), share = RoomPalette.wordOpacity(selected: false, hovering: false)
        for (name, picture) in try Self.brightPictures() {
            for dark in [true, false] {
                for reading in [RoomReading.usual, .shaded, .solid] {
                    let ground = try #require(RoomGroundMaker.make(picture: picture, kind: .still, geometry: RoomGeometry(size: size, contentX: frame.contentX, scale: 1, dark: dark, reading: reading)))
                    let pixels = try Pixels(ground.soft, size: size)
                    var worst = 21.0
                    for y in stride(from: Int(RoomMetrics.pageTop), to: pixels.height, by: 6) { for x in stride(from: 0, to: pixels.width, by: 6) {
                        worst = min(worst, pixels.contrast(ofWhite: share, x, y))
                    } }
                    #expect(worst >= 4.5, "\(size), \(name), dark \(dark), \(reading): \(worst)")
                }
            }
        }
    }

    @MainActor private final class OnePicture: RoomPictureProviding {
        let picture: RoomStagePicture
        init(_ picture: CGImage) { self.picture = RoomStagePicture(picture) }
        func cached(_ subject: RoomSubject) -> RoomStagePicture? { picture }
        func updates(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> { AsyncStream { $0.finish() } }
    }

    /// The buttons at the right of a list's heading (添加, 筛选, the choice of layout) stand beyond the list's own shade, on the still in focus.
    @MainActor @Test func theButtonsBesideTheHeadingOfAListAreReadable() throws {
        let sky = try Self.picture { x, _ in x < 300 ? (20, 40, 70) : (150, 205, 245) }
        for size in [CGSize(width: 1180, height: 760), CGSize(width: 1600, height: 1000)] {
            let frame = RoomLayout.frame(windowSize: size)
            for (name, picture) in try Self.brightPictures() + [("sky", sky)] {
                for dark in [true, false] {
                    let provider = OnePicture(picture), stage = RoomStage()
                    stage.makesInPlace = true
                    stage.isDark = dark
                    stage.provider = provider
                    stage.setGeometry(RoomGeometry(size: size, contentX: frame.contentX, scale: 1))
                    stage.setFocus(.list)
                    stage.show(RoomSubject(id: name, source: .pictures(still: nil, poster: NSImage())))
                    let renderer = ImageRenderer(content: RoomGroundView(stage: stage).frame(width: size.width, height: size.height))
                    let pixels = try Pixels(try #require(renderer.cgImage), size: size)
                    var word = 21.0, button = 21.0
                    for y in stride(from: Int(RoomMetrics.pageTop), to: Int(RoomMetrics.pageTop + RoomMetrics.topBarHeight), by: 4) { for x in stride(from: Int(frame.lead), to: pixels.width, by: 6) {
                        word = min(word, pixels.contrast(ofWhite: RoomPalette.wordOpacity(selected: false, hovering: false), x, y))
                        button = min(button, pixels.contrast(ofWhite: 1, plate: 0.14, x, y))
                    } }
                    #expect(word >= 4.5 && button >= 4.5, "\(size), \(name), dark \(dark): \(word), \(button)")
                }
            }
        }
        let size = CGSize(width: 1180, height: 760), usual = try Self.picture { _, y in y < 180 ? (70, 90, 110) : (40, 45, 60) }
        let ground = try #require(RoomGroundMaker.make(picture: usual, kind: .still, geometry: RoomGeometry(size: size, contentX: 216, scale: 1)))
        #expect(ground.head == 0, "a film that is not too bright stays as it is")
    }

    /// Increase Contrast and Reduce Transparency: 92 % of the film's dark colour where the text begins, and with the second no picture out of focus.
    @Test func theSystemsSwitchesPutMoreShadeUnderTheText() throws {
        let size = CGSize(width: 1180, height: 760), grey = try Self.picture { _, _ in (120, 120, 120) }
        let stripes = try Self.picture { x, _ in x / 80 % 2 == 0 ? (170, 90, 40) : (30, 50, 110) }
        for dark in [true, false] {
            func made(_ picture: CGImage, _ reading: RoomReading) throws -> RoomGround {
                try #require(RoomGroundMaker.make(picture: picture, kind: .still, geometry: RoomGeometry(size: size, contentX: 0, scale: 1, dark: dark, reading: reading)))
            }
            // Read where the shade from above has ended and the one from below has not begun.
            func share(_ reading: RoomReading) throws -> Double {
                let ground = try made(grey, reading), ink = try #require(ground.ink.color.usingColorSpace(.sRGB)), pixels = try Pixels(ground.clear, size: size)
                return (120.0 / 255 - pixels.red(2, 190)) / (120.0 / 255 - ink.redComponent)
            }
            for (reading, wanted) in [(RoomReading.usual, 0.80), (.shaded, 0.92), (.solid, 0.92)] {
                let found = try share(reading)
                #expect(abs(found - wanted) < 0.03, "\(reading): \(found)")
            }

            let solid = try made(stripes, .solid), pixels = try Pixels(solid.soft, size: size)
            let ends = [solid.ink.color, solid.ink.solid].compactMap { $0.usingColorSpace(.sRGB)?.redComponent }
            for x in stride(from: 0, to: pixels.width - 12, by: 12) {
                #expect(abs(pixels.red(x, 300) - pixels.red(x + 12, 300)) < 0.012, "no stripe of the picture at \(x)")
                #expect(pixels.red(x, 300) >= ends[0] - 0.01 && pixels.red(x, 300) <= ends[1] + 0.01, "only the film's own colour at \(x)")
            }
            let still = try Pixels(solid.clear, size: size)
            #expect(abs(still.red(1000, 90) - still.red(1080, 90)) > 0.1, "in focus the still is still there")
        }
        #expect(RoomReading.of(reduceTransparency: true, increaseContrast: true) == .solid && RoomReading.of(reduceTransparency: false, increaseContrast: true) == .shaded
            && RoomReading.of(reduceTransparency: false, increaseContrast: false) == .usual)
    }

    @Test func theGroundFillsNarrowWideAndTallWindows() throws {
        let still = try Self.picture { x, _ in x % 2 == 0 ? (200, 120, 60) : (60, 120, 200) }, poster = try Self.picture(300, 450) { _, y in y < 200 ? (240, 200, 90) : (40, 90, 160) }
        for size in [CGSize(width: 640, height: 400), CGSize(width: 2400, height: 500), CGSize(width: 700, height: 1600), CGSize(width: 1180, height: 760)] {
            for (picture, kind) in [(still, RoomPicture.still), (poster, .poster), (nil, .none)] as [(CGImage?, RoomPicture)] {
                let geometry = RoomGeometry(size: size, contentX: RoomLayout.frame(windowSize: size).contentX, scale: 1)
                let ground = try #require(RoomGroundMaker.make(picture: picture, kind: kind, geometry: geometry), "\(size) \(kind)")
                for image in [ground.soft, ground.clear] {
                    let pixels = try Pixels(image, size: size)
                    for x in stride(from: 0, to: pixels.width, by: 37) { for y in stride(from: 0, to: pixels.height, by: 37) {
                        #expect(pixels.alpha(x, y) >= 254, "\(size) \(kind) at \(x), \(y)")
                    } }
                    #expect(pixels.alpha(pixels.width - 1, pixels.height - 1) >= 254 && pixels.alpha(0, pixels.height - 1) >= 254)
                    // Where the still meets its mirror image and its reflection: no seam.
                    let seam = (x: Int(geometry.contentX), y: Int(geometry.stillHeight.rounded()))
                    for d in -2...2 {
                        if seam.x > 2 { #expect(pixels.alpha(seam.x + d, 40) >= 254) }
                        if seam.y + 2 < pixels.height { #expect(pixels.alpha(pixels.width / 2, seam.y + d) >= 254) }
                    }
                }
            }
        }
    }

    @MainActor @Test func aPictureIsAStillByItsShape() throws {
        #expect(RoomStagePicture(try Self.picture { _, _ in (1, 2, 3) }).kind == .still)
        #expect(RoomStagePicture(try Self.picture(300, 450) { _, _ in (1, 2, 3) }).kind == .poster)
        #expect(RoomStagePicture(try Self.picture(300, 300) { _, _ in (1, 2, 3) }).kind == .poster)
        let wide = NSImage(cgImage: try Self.picture { _, _ in (1, 2, 3) }, size: .zero), tall = NSImage(cgImage: try Self.picture(300, 450) { _, _ in (1, 2, 3) }, size: .zero)
        #expect(RoomPictureProvider.best(still: tall, poster: wide)?.kind == .still, "whatever the page calls it")
        #expect(RoomPictureProvider.best(still: nil, poster: nil) == nil)
        // 22: a related series without a still brings its own poster under the name of the still.
        let own = NSImage(cgImage: try Self.picture(200, 300) { _, _ in (4, 5, 6) }, size: .zero)
        #expect(RoomPictureProvider.best(still: own, poster: tall)?.image.width == 200)
    }
}
