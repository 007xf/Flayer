import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The numbers of the room: the layout at the four window widths, the strengths of the band of light, and the contrast of its text on a
/// ground made from a bright picture.
@Suite("Room tokens")
struct RoomTokensTests {
    typealias C = FlayerContrastTests

    // MARK: Layout

    @Test func theFourWidthsHaveTheSpecifiedColumns() {
        struct Row { let size: CGSize; let width: RoomLayout.Width; let contentX, lead, margin, title, large, still, poster, gap: CGFloat }
        let rows = [
            Row(size: CGSize(width: 520, height: 600), width: .tight, contentX: 0, lead: 24, margin: 24, title: 30, large: 32, still: 200, poster: 116, gap: 14),
            Row(size: CGSize(width: 800, height: 600), width: .narrow, contentX: 0, lead: 32, margin: 32, title: 36, large: 38, still: 200, poster: 116, gap: 14),
            Row(size: CGSize(width: 1180, height: 760), width: .regular, contentX: 216, lead: 248, margin: 32, title: 42, large: 46, still: 236, poster: 136, gap: 18),
            Row(size: CGSize(width: 1728, height: 1080), width: .wide, contentX: 216, lead: 264, margin: 48, title: 52, large: 56, still: 280, poster: 160, gap: 22),
        ]
        for row in rows {
            let f = RoomLayout.frame(windowSize: row.size)
            #expect(f.width == row.width && f.contentX == row.contentX && f.lead == row.lead && f.margin == row.margin, "\(row.size)")
            #expect(f.titleSize == row.title && f.largeTitleSize == row.large, "\(row.size)")
            #expect(f.stillWidth == row.still && f.posterWidth == row.poster && f.pictureGap == row.gap, "\(row.size)")
            #expect(f.leadInContent == f.margin, "the text begins one margin into the content column")
        }
        #expect(RoomLayout.frame(windowSize: CGSize(width: 1180, height: 760), sidebarWidth: 264).lead == 296, "a language with a wide sidebar")
        #expect(RoomLayout.frame(windowSize: CGSize(width: 640, height: 400)).width == .tight, "the smallest window is still tight")
        #expect(RoomLayout.frame(windowSize: CGSize(width: 641, height: 400)).width == .narrow)
        let hidden = RoomLayout.frame(windowSize: CGSize(width: 1180, height: 760), sidebarHidden: true)
        #expect(hidden.width == .narrow && hidden.contentX == 0 && !hidden.sidebarVisible)
    }

    @Test func theSidebarShowsInBothLayoutsFromTheSameWidth() {
        let first = FlayerMetrics.homeSidebarWidth + FlayerMetrics.homeContentBreakpoint
        for width in [first - 1, first, first + 200] {
            #expect(RoomLayout.frame(windowSize: CGSize(width: width, height: 700)).sidebarVisible == HomeLayout.frame(windowWidth: width).sidebarVisible, "\(width)")
        }
        #expect(!RoomLayout.frame(windowSize: CGSize(width: first - 1, height: 700)).sidebarVisible)
    }

    @Test func theFirstShelfStandsOnTheLowerEdgeUntilTheWindowIsTooLow() {
        let regular = RoomLayout.frame(windowSize: CGSize(width: 1180, height: 760))
        #expect(regular.shelfTop == 498 && regular.heroBottom == 442)
        #expect(RoomLayout.frame(windowSize: CGSize(width: 1180, height: 400)).shelfTop == 360)
        #expect(RoomLayout.frame(windowSize: CGSize(width: 1728, height: 1080)).shelfTop == 780, "a wide window's posters are taller")
        #expect(RoomLayout.frame(windowSize: CGSize(width: 640, height: 400)).shelfTop(belowWords: true) == 392 && regular.shelfTop(belowWords: true) == 498)
        #expect(FlayerMetrics.homeTopRowHeight == 60 && RoomMetrics.pageTop == 96)
    }

    // MARK: Band of light

    @Test func theBandRunsOutToTheRight() {
        func opacities(_ strength: Double, _ more: Bool) -> [Double] {
            RoomPalette.beamStops(strength: strength, increasedContrast: more).map { C.resolve($0.color, .darkAqua).a }
        }
        let band = opacities(1, false)
        #expect(zip(band, [0.21, 0.11, 0]).allSatisfy { abs($0 - $1) < 0.005 }, "\(band)")
        #expect(RoomPalette.beamStops().map(\.location) == [0, 0.45, 1])
        #expect(abs(opacities(RoomPalette.hoverBeam, false)[0] - 0.21 * 0.45) < 0.005, "the row under the pointer is fainter")
        #expect(abs(opacities(1, true)[0] - 0.34) < 0.005)
    }

    @Test func theArrowsStopAtTheEndsOfAList() {
        let order = ["a", "b", "c"]
        #expect(RoomKeys.next(in: order, from: "a", step: 1) == "b")
        #expect(RoomKeys.next(in: order, from: "c", step: 1) == "c")
        #expect(RoomKeys.next(in: order, from: "a", step: -1) == "a")
        #expect(RoomKeys.next(in: order, from: nil, step: 1) == nil)
        #expect(RoomKeys.next(in: order, from: "gone", step: 1) == nil)
    }

    // MARK: Contrast on a bright still

    /// The luminance of the ground where the text of a page stands, bright end first.
    @MainActor private func ground(_ image: CGImage, in area: CGRect, of size: CGSize) throws -> [C.RGB] {
        let rep = NSBitmapImageRep(cgImage: image)
        let kx = CGFloat(rep.pixelsWide) / size.width, ky = CGFloat(rep.pixelsHigh) / size.height
        var found: [C.RGB] = []
        for y in stride(from: area.minY, to: area.maxY, by: 8) {
            for x in stride(from: area.minX, to: area.maxX, by: 8) {
                // The components as they are: `colorAt` hands back the picture's sRGB values under the name of calibrated RGB, and converting
                // that to sRGB makes every colour brighter than it is (0.373 becomes 0.448).
                let c = try #require(rep.colorAt(x: Int(x * kx), y: Int(y * ky)))
                found.append(C.RGB(r: Double(c.redComponent), g: Double(c.greenComponent), b: Double(c.blueComponent), a: 1))
            }
        }
        return found.sorted { $0.luminance > $1.luminance }
    }

    @MainActor @Test(arguments: [true, false])
    func textIsLegibleOnAGroundMadeFromABrightPicture(dark: Bool) throws {
        let size = CGSize(width: 1180, height: 760)
        let frame = RoomLayout.frame(windowSize: size)
        let made = try #require(FlayerRoomGalleryPicture.ground(size, contentX: frame.contentX, dark: dark))
        // The words about the film, the sidebar's rows, and out of focus the whole text column.
        let hero = CGRect(x: frame.lead, y: 270, width: 300, height: frame.heroBottom - 270)
        let sidebar = CGRect(x: RoomMetrics.sidebarInset, y: 104, width: 180, height: 360)
        let reading = CGRect(x: frame.lead, y: RoomMetrics.pageTop, width: RoomMetrics.textColumn, height: 600)
        let sidebarGround = try #require(try ground(made.clear, in: sidebar, of: size).first)
        expectLegible("sidebar, dark \(dark)", on: sidebarGround, [.text, .textSecondary])
        // This picture has a nearly white sky behind the words about the film, brighter than any still the shade was chosen on.
        let heroGround = try #require(try ground(made.clear, in: hero, of: size).first)
        let softGround = try #require(try ground(made.soft, in: reading, of: size).first)
        expectLegible("the headings of the sidebar, dark \(dark)", on: sidebarGround, [.textTertiary])
        // The words about the film are white, and white at 90 %; nothing there is quieter.
        expectLegible("hero, dark \(dark)", on: heroGround, [.text, .textSecondary])
        expectLegible("out of focus, dark \(dark)", on: softGround)
    }

    @MainActor private func expectLegible(_ name: String, on brightest: C.RGB, _ roles: [FlayerToken.Role] = [.text, .textSecondary, .textTertiary]) {
        for role in roles {
            let text = C.resolve(RoomPalette.color(role, increasedContrast: false), .darkAqua).over(brightest)
            let ratio = C.ratio(text, brightest)
            print("room \(name) \(role): \(ratio)")
            #expect(ratio >= 4.5, "\(name), \(role): \(ratio)")
        }
        // A word that is not chosen is large and bold.
        let word = C.RGB(r: 1, g: 1, b: 1, a: RoomPalette.wordOpacity(selected: false, hovering: false)).over(brightest)
        #expect(C.ratio(word, brightest) >= 3, "\(name): a word that is not chosen")
    }

    @Test func textOnTheBandOfLightAndOnOpaqueGlassIsLegible() {
        for hue in stride(from: CGFloat(0), to: 1, by: 0.1) {
            for dark in [true, false] {
                let ink = RoomInk(hue: hue, saturation: 0.62, dark: dark)
                let ground = C.resolve(ink.color, .darkAqua)
                for more in [false, true] {
                    let lit = C.resolve(RoomPalette.beamStops(increasedContrast: more)[0].color, .darkAqua).over(ground)
                    let text = C.resolve(RoomPalette.color(.textSecondary, increasedContrast: more), .darkAqua).over(lit)
                    #expect(C.ratio(text, lit) >= 4.5, "band of light, hue \(hue), contrast \(more): \(C.ratio(text, lit))")
                }
                let solid = C.resolve(ink.solid, .darkAqua)
                #expect(C.ratio(.white, solid) >= 4.5, "opaque control, hue \(hue)")
            }
        }
        let white = C.resolve(RoomPalette.color(.prominentFill, increasedContrast: false), .darkAqua)
        #expect(C.ratio(C.resolve(RoomPalette.color(.onProminent, increasedContrast: false), .darkAqua).over(white), white) >= 4.5)
    }

    /// The components as they are, without a colour space: black and white at an opacity, and the ink's own numbers.
    private func layer(_ colour: NSColor, _ opacity: Double, over ground: C.RGB) -> C.RGB {
        C.RGB(r: Double(colour.redComponent), g: Double(colour.greenComponent), b: Double(colour.blueComponent), a: opacity).over(ground)
    }

    @Test func wordsOverAWhiteFilmAreLegible() {
        let white = C.RGB(r: 1, g: 1, b: 1, a: 1)
        func black(_ opacity: Double, over ground: C.RGB) -> C.RGB { C.RGB(r: 0, g: 0, b: 0, a: opacity).over(ground) }
        for more in [false, true] {
            var grounds = [("no still", black(more ? RoomPalette.filmSolid : RoomPalette.filmWithoutStill, over: white))]
            for dark in [true, false] {
                for hue in stride(from: CGFloat(0), to: 1, by: 0.1) {
                    let ink = RoomInk(hue: hue, saturation: 0.62, dark: dark).color
                    grounds.append(("still, hue \(hue), dark \(dark)", black(more ? RoomPalette.filmDimContrast : RoomPalette.filmDim, over: layer(ink, RoomPalette.filmInk, over: white))))
                    grounds.append(("reduced transparency, hue \(hue), dark \(dark)", layer(ink, RoomPalette.filmSolid, over: white)))
                }
            }
            for (name, ground) in grounds {
                for role in [FlayerToken.Role.text, .textSecondary, .textTertiary] {
                    let ratio = C.ratio(C.resolve(RoomPalette.color(role, increasedContrast: more), .darkAqua).over(ground), ground)
                    #expect(ratio >= 4.5, "\(name), \(role), contrast \(more): \(ratio)")
                }
            }
        }
    }

    /// Over the pages the words stand on the film's ground out of focus, never on the page itself. The worst one is made of a white still.
    @MainActor @Test func wordsOverAPageWithAWhiteStillAreLegible() throws {
        let size = CGSize(width: 1180, height: 760), frame = RoomLayout.frame(windowSize: size)
        let context = try #require(CGContext(data: nil, width: 1280, height: 720, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
        for dark in [true, false] {
            let made = try #require(RoomGroundMaker.make(picture: context.makeImage(), kind: .still, geometry: RoomGeometry(size: size, contentX: frame.contentX, scale: 1, dark: dark)))
            let page = CGRect(x: frame.contentX + 1, y: 0, width: size.width - frame.contentX - 2, height: size.height - 1)
            let brightest = try #require(try ground(made.soft, in: page, of: size).first)
            for more in [false, true] {
                let dim = Double(NSColor(RoomPalette.overlayDim(increasedContrast: more)).alphaComponent)
                let under = C.RGB(r: 0, g: 0, b: 0, a: dim).over(brightest)
                for role in [FlayerToken.Role.text, .textSecondary, .textTertiary] {
                    let ratio = C.ratio(C.resolve(RoomPalette.color(role, increasedContrast: more), .darkAqua).over(under), under)
                    #expect(ratio >= 4.5, "dark \(dark), \(role), contrast \(more): \(ratio)")
                }
            }
        }
    }

    @Test func theDrawerIsDarkEnoughOverAWhitePageWhereItsRowsStand() {
        // The rows end at the drawer's width; the shade reaches 2.9 times as far.
        let edge = 1 / RoomMetrics.drawerShadeSpread
        for more in [false, true] {
            let stops = RoomPalette.sideShadeStops(increasedContrast: more)
            let (a, b) = (stops[0], stops[1])
            #expect(b.location > edge, "the rows stand on the first, darkest stretch")
            let t = Double(edge / b.location)
            let shade = C.resolve(a.color, .darkAqua).a * (1 - t) + C.resolve(b.color, .darkAqua).a * t
            let ground = C.RGB(r: 0, g: 0, b: 0, a: shade).over(.white)
            for role in [FlayerToken.Role.textSecondary, .textTertiary] {
                #expect(C.ratio(C.resolve(RoomPalette.color(role, increasedContrast: more), .darkAqua).over(ground), ground) >= 4.5, "\(role), contrast \(more)")
            }
        }
    }
}
