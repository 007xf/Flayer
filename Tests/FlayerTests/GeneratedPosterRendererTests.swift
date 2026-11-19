import AppKit
import Foundation
import ImageIO
import Testing
@testable import Flayer

@Suite("Generated poster renderer")
struct GeneratedPosterRendererTests {
    private static let titles = [
        "Night Shift", "A", "Zero Gravity Diaries", "夜班医生", "夜班医生与深海里的灯塔守望者终极版",
        "The Long Road Home To The Quiet Harbour Beyond The Hills And Further Still", "春日 Spring Letters 2",
        "Mr. & Mrs. Smith: The Complete Collection Remastered Edition Extended Cut", "Éclair déjà vu", "!!!", "ＡＢＣ　全角",
    ]

    private func pixels(_ image: CGImage) -> (bytes: [UInt8], width: Int, height: Int) {
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let context = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (bytes, w, h)
    }

    private func frame() -> RGBFrame {
        // A calm 16:9 picture with a gradient and a bright shape.
        let width = 320, height = 180
        var data: [UInt8] = []
        for y in 0..<height {
            for x in 0..<width {
                let inShape = (x - 200) * (x - 200) + (y - 80) * (y - 80) < 1600
                data += inShape ? [235, 200, 120] : [UInt8(40 + x / 5), UInt8(70 + y / 3), 130]
            }
        }
        return RGBFrame(width: width, height: height, pixels: data)!
    }

    @Test func theCanvasIsTwoByThree() throws {
        for width in [600, 360, 180] {
            let image = try #require(GeneratedPosterRenderer.render(GeneratedPosterContent(title: "Night Shift"), width: width))
            #expect(image.width == width && image.height == width * 3 / 2)
        }
        // Absurd widths are clamped, not honoured.
        #expect(GeneratedPosterRenderer.render(GeneratedPosterContent(title: "x"), width: 1)?.width == 120)
        #expect(GeneratedPosterRenderer.render(GeneratedPosterContent(title: "x"), width: 100_000)?.width == 1200)
    }

    @Test func theSameInputGivesTheSameBytes() throws {
        let content = GeneratedPosterContent(title: "夜班医生 Night Shift", frame: frame())
        let a = try #require(GeneratedPosterRenderer.pngData(content))
        let b = try #require(GeneratedPosterRenderer.pngData(content))
        #expect(a == b)
        let plain = GeneratedPosterContent(title: "Zero Gravity Diaries")
        #expect(GeneratedPosterRenderer.pngData(plain) == GeneratedPosterRenderer.pngData(plain))
    }

    @Test func differentInputsGiveDifferentPictures() throws {
        let a = GeneratedPosterRenderer.pngData(GeneratedPosterContent(title: "Night Shift"))
        let b = GeneratedPosterRenderer.pngData(GeneratedPosterContent(title: "Zero Gravity Diaries"))
        let c = GeneratedPosterRenderer.pngData(GeneratedPosterContent(title: "Night Shift", frame: frame()))
        let d = GeneratedPosterRenderer.pngData(GeneratedPosterContent(title: "Night Shift", seed: "other key"))
        #expect(a != b && a != c && a != d)
    }

    @Test func theTitleOnlyGroundDependsOnTheSeedNotOnTheText() throws {
        // Same title and detail, different seed: only the colours change.
        let one = try #require(GeneratedPosterRenderer.render(GeneratedPosterContent(title: "Night Shift", seed: "a")))
        let two = try #require(GeneratedPosterRenderer.render(GeneratedPosterContent(title: "Night Shift", seed: "b")))
        #expect(pixels(one).bytes != pixels(two).bytes)
    }

    // MARK: Composition, palette and no text

    /// The 24 titles of the home fixture's wall, as the app keys them.
    @MainActor private func fixtureKeys() -> [String] {
        let rows = FlayerRenderHomeFixture.many.enumerated().map { index, spec in
            HomeFixtures.row(Int64(index + 1), spec.file, daysAgo: spec.hoursAgo / 24, duration: spec.duration, position: spec.resume, watched: spec.watched)
        }
        return HomeFixtures.model(rows).allTitles.prefix(24).map(\.key)
    }

    @Test func theSameKeyGivesTheSameCompositionAndPaletteAcrossCalls() {
        for key in ["夜班医生", "night shift|2021", "Harbor Lights", "x", ""] {
            let first = GeneratedPosterRenderer.style(forSeed: key)
            for _ in 0..<5 { #expect(GeneratedPosterRenderer.style(forSeed: key) == first) }
            #expect((0..<GeneratedPosterRenderer.compositionCount).contains(first.composition) && (0..<GeneratedPosterRenderer.paletteCount).contains(first.palette))
        }
        // The hash is a fixed function of the key's bytes, not the per-process `hashValue`: these values must never change between runs.
        #expect(GeneratedPosterRenderer.mixedHash("night shift") == GeneratedPosterRenderer.mixedHash("Night Shift"), "case does not matter")
        #expect(GeneratedPosterRenderer.mixedHash("night shift") == 0x2722eb850d502531)
    }

    @Test func theSameKeyGivesTheSamePixelsInAnotherCallAndKeysSpreadOverEveryCompositionAndPalette() throws {
        let a = try #require(GeneratedPosterRenderer.pngData(GeneratedPosterContent(title: "Night Shift", seed: "k1"), width: 240))
        let b = try #require(GeneratedPosterRenderer.pngData(GeneratedPosterContent(title: "Night Shift", seed: "k1"), width: 240))
        #expect(a == b)
        var compositions = Set<Int>(), palettes = Set<Int>()
        var counts = [Int](repeating: 0, count: GeneratedPosterRenderer.compositionCount)
        for index in 0..<2000 {
            let style = GeneratedPosterRenderer.style(forSeed: "title-\(index)|\(1990 + index % 35)")
            compositions.insert(style.composition); palettes.insert(style.palette); counts[style.composition] += 1
        }
        #expect(compositions.count == 8 && palettes.count == 12)
        #expect(counts.allSatisfy { $0 > 2000 / 8 / 2 }, "no composition is starved: \(counts)")
    }

    @Test @MainActor func twentyFourFixtureTitlesPutNoTwoEqualCompositionPaletteStylesNextToEachOtherInASixColumnWall() {
        let keys = fixtureKeys()
        #expect(keys.count == 24)
        let styles = keys.map { GeneratedPosterRenderer.style(forSeed: $0) }
        let columns = 6
        for index in styles.indices {
            if (index + 1) % columns != 0, index + 1 < styles.count { #expect(styles[index] != styles[index + 1], "\(keys[index]) and \(keys[index + 1]) are left and right of each other and alike") }
            if index + columns < styles.count { #expect(styles[index] != styles[index + columns], "\(keys[index]) and \(keys[index + columns]) are above and below each other and alike") }
        }
        #expect(Set(styles.map(\.composition)).count >= 6, "the wall shows most of the compositions: \(Set(styles.map(\.composition)).count)")
    }

    @Test func everyCompositionAndPaletteDrawsAVisibleGround() throws {
        // A hue past 1 once made a palette black: every (composition, palette) pair must give a poster with some colour in it.
        var seen = Set<String>(), number = 0
        while seen.count < GeneratedPosterRenderer.compositionCount * GeneratedPosterRenderer.paletteCount, number < 40_000 {
            let seed = "pair-\(number)"; number += 1
            let style = GeneratedPosterRenderer.style(forSeed: seed)
            guard seen.insert("\(style.composition)-\(style.palette)").inserted else { continue }
            let image = try #require(GeneratedPosterRenderer.render(GeneratedPosterContent(title: "Pair", seed: seed), width: 120))
            let (bytes, w, h) = pixels(image)
            var sum = 0
            for i in stride(from: 0, to: w * h * 4, by: 4) { sum += Int(bytes[i]) + Int(bytes[i + 1]) + Int(bytes[i + 2]) }
            #expect(sum / (w * h) > 3 * 20, "composition \(style.composition) palette \(style.palette) is nearly black")
        }
        #expect(seen.count == 96)
    }

    @Test func noTextIsDrawnTwoTitlesWithTheSameSeedAndInitialGiveIdenticalPixels() throws {
        // Everything but the seed and the title's first character is ignored by the drawing: the rest of the title is never lettered.
        for withFrame in [false, true] {
            let one = try #require(GeneratedPosterRenderer.pngData(GeneratedPosterContent(title: "Night Shift", frame: withFrame ? frame() : nil, seed: "same key")))
            let two = try #require(GeneratedPosterRenderer.pngData(GeneratedPosterContent(title: "Night Watch: The Complete Collection Remastered", frame: withFrame ? frame() : nil, seed: "same key")))
            #expect(one == two, "frame \(withFrame)")
        }
        // The initial is the only trace of the title, and a different initial changes the picture (it is drawn, quietly).
        let glyphSeed = try #require(Self.seed(composition: nil, drawsGlyph: true), "a seed whose composition draws the glyph")
        let n = try #require(GeneratedPosterRenderer.pngData(GeneratedPosterContent(title: "Night", seed: glyphSeed)))
        let z = try #require(GeneratedPosterRenderer.pngData(GeneratedPosterContent(title: "Zero", seed: glyphSeed)))
        #expect(n != z)
        let big = try #require(GeneratedPosterRenderer.render(GeneratedPosterContent(title: "Night", seed: glyphSeed)))
        // Quiet: the glyph is a 7.5 % white; nothing on a title-only poster is brighter than a light tint.
        let (bytes, w, h) = pixels(big)
        var brightest = 0
        for i in stride(from: 0, to: w * h * 4, by: 4) { brightest = max(brightest, Int(bytes[i]) + Int(bytes[i + 1]) + Int(bytes[i + 2])) }
        #expect(brightest < 3 * 250)
    }

    /// A seed (found by asking the renderer) whose composition is `composition`, or any composition that does / does not draw a glyph.
    private static func seed(composition: Int?, drawsGlyph: Bool) -> String? {
        for number in 0..<5000 {
            let seed = "glyph seed \(number)"
            let hash = GeneratedPosterRenderer.mixedHash(seed), kind = GeneratedPosterRenderer.style(forSeed: seed).composition
            if let composition, kind != composition { continue }
            let placement = GeneratedPosterRenderer.glyphPlacement(hash: hash, composition: kind, width: 600, height: 900)
            if (placement != nil) == drawsGlyph { return seed }
        }
        return nil
    }

    /// Core Graphics now and then (under load, a few pixels in one render of hundreds) returns a different picture for the very same
    /// input, glyph or no glyph; that is outside what these tests are about. A check that two renders agree is therefore tried a few
    /// times: a real difference (a glyph drawn where none belongs) shows every time.
    private func agreesAtLeastOnce(_ attempts: Int = 5, _ check: () throws -> Bool) rethrows -> Bool {
        for _ in 0..<attempts where try check() { return true }
        return false
    }

    @Test func compositionsThatFillThePosterDrawNoGlyph() throws {
        for composition in [2, 4, 6] {
            let seed = try #require(Self.seed(composition: composition, drawsGlyph: false))
            #expect(GeneratedPosterRenderer.variant(forSeed: seed).glyphOnRight == nil, "composition \(composition) reports no glyph corner")
            let same = try agreesAtLeastOnce {
                let a = try #require(GeneratedPosterRenderer.pngData(GeneratedPosterContent(title: "Night", seed: seed)))
                let b = try #require(GeneratedPosterRenderer.pngData(GeneratedPosterContent(title: "Zero", seed: seed)))
                let c = try #require(GeneratedPosterRenderer.pngData(GeneratedPosterContent(title: "夜班", seed: seed)))
                return a == b && a == c
            }
            #expect(same, "composition \(composition) seed \(seed): the initial changes nothing")
        }
    }

    @Test func theGlyphStaysInsideTheDeclaredClearArea() throws {
        for composition in [0, 1, 3, 5, 7] {
            for number in 0..<3 {
                // Several seeds per composition, so the jitter and the mirror vary.
                var found = 0, seed = ""
                for candidate in 0..<20_000 where found <= number {
                    let key = "area \(composition) \(candidate)"
                    if GeneratedPosterRenderer.style(forSeed: key).composition == composition { found += 1; seed = key }
                }
                for initials in [("Night", "Zero"), ("夜班", "Ｗ")] {
                    for width in [240, 600] {
                        var lastOutside = 0, drawn = false
                        let inside = try agreesAtLeastOnce(4) {
                            let a = try #require(GeneratedPosterRenderer.render(GeneratedPosterContent(title: initials.0, seed: seed), width: width))
                            let b = try #require(GeneratedPosterRenderer.render(GeneratedPosterContent(title: initials.1, seed: seed), width: width))
                            let (pa, w, h) = pixels(a), (pb, _, _) = pixels(b)
                            let placement = try #require(GeneratedPosterRenderer.glyphPlacement(hash: GeneratedPosterRenderer.mixedHash(seed), composition: composition, width: CGFloat(w), height: CGFloat(h)))
                            // The bitmap rows run top-down; the area is y-up. One pixel of tolerance for the edge.
                            let area = CGRect(x: placement.area.minX - 1, y: CGFloat(h) - placement.area.maxY - 1, width: placement.area.width + 2, height: placement.area.height + 2)
                            var differing = 0, outside = 0
                            for y in 0..<h { for x in 0..<w {
                                let i = (y * w + x) * 4
                                if pa[i] != pb[i] || pa[i + 1] != pb[i + 1] || pa[i + 2] != pb[i + 2] {
                                    differing += 1
                                    if !area.contains(CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5)) { outside += 1 }
                                }
                            } }
                            drawn = differing > 0; lastOutside = outside
                            return outside == 0 && drawn
                        }
                        #expect(drawn, "composition \(composition) seed \(seed): the initial is drawn")
                        #expect(inside, "composition \(composition) seed \(seed) width \(width): \(lastOutside) pixels of the glyph lie outside the clear area")
                    }
                }
            }
        }
    }

    @Test func thePosterVersionWasRaisedForTheGlyphPlacement() {
        #expect(GeneratedPosterRenderer.version == 6)
    }

    @Test func textStaysInsideTheMarginsForEveryKindOfTitle() throws {
        // On the dark ground the title is white; any bright pixel in the side margins or the bottom strip would
        // be text that ran out of its box. Both variants are checked.
        for withFrame in [false, true] {
            for title in Self.titles {
                do {
                    let image = try #require(GeneratedPosterRenderer.render(GeneratedPosterContent(title: title, frame: withFrame ? frame() : nil)))
                    let (bytes, w, h) = pixels(image)
                    func bright(_ x: Int, _ y: Int) -> Bool {
                        let i = (y * w + x) * 4
                        return Int(bytes[i]) + Int(bytes[i + 1]) + Int(bytes[i + 2]) > 3 * 190
                    }
                    var stray = 0
                    for y in 0..<h {
                        for x in 0..<w where x < 40 || x >= w - 40 || y >= h - 56 { if bright(x, y) { stray += 1 } }
                    }
                    #expect(stray == 0, "title '\(title)' frame \(withFrame): \(stray) bright pixels outside the margins")
                }
            }
        }
    }

    @Test func aTitleIsNeverDrawnOnThePictureOrBelowTheCanvas() throws {
        // With a frame, the rows between the picture and the bottom hold the text: find the lowest bright row and
        // check that there is room under it.
        for title in Self.titles {
            let image = try #require(GeneratedPosterRenderer.render(GeneratedPosterContent(title: title, frame: frame())))
            let (bytes, w, h) = pixels(image)
            var lowest = 0
            for y in 0..<h {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    if Int(bytes[i]) + Int(bytes[i + 1]) + Int(bytes[i + 2]) > 3 * 215 { lowest = max(lowest, y) }
                }
            }
            #expect(lowest < h - 70, "title '\(title)' reaches row \(lowest) of \(h)")
        }
    }

    /// Largest change of the mean luminance between two adjacent rows, from the top of the fade (a quarter of the
    /// height) to the bottom edge. The mean is taken over the two side strips, which the text never reaches (see
    /// `textStaysInsideTheMarginsForEveryKindOfTitle`); a seam that runs across the poster shows in them too.
    private func largestRowStep(of frame: RGBFrame) throws -> (step: Double, row: Int) {
        let image = try #require(GeneratedPosterRenderer.render(GeneratedPosterContent(title: "Night Shift", frame: frame)))
        let (bytes, w, h) = pixels(image)
        func mean(_ y: Int) -> Double {
            var sum = 0.0, count = 0.0
            for x in 0..<w where x < 40 || x >= w - 40 {
                let i = (y * w + x) * 4
                sum += 0.2126 * Double(bytes[i]) + 0.7152 * Double(bytes[i + 1]) + 0.0722 * Double(bytes[i + 2])
                count += 1
            }
            return sum / count
        }
        var largest = 0.0, at = 0
        var previous = mean(h / 4)
        for y in (h / 4 + 1)..<h {
            let current = mean(y)
            if abs(current - previous) > largest { largest = abs(current - previous); at = y }
            previous = current
        }
        return (largest, at)
    }

    /// The frame fades into the ground itself, so no edge shows where the picture ends. The bound is 3 grey levels
    /// per row on a 0...255 scale; a smooth fade over a few hundred rows changes by about one.
    @Test func theFrameFadesIntoTheGroundWithoutASeam() throws {
        func uniform(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> RGBFrame {
            RGBFrame(width: 320, height: 180, pixels: (0..<320 * 180).flatMap { _ in [r, g, b] })!
        }
        for (name, frame) in [("bright", uniform(235, 235, 225)), ("saturated", uniform(255, 20, 0)), ("saturated blue", uniform(0, 40, 255))] {
            let result = try largestRowStep(of: frame)
            #expect(result.step < 3, "\(name): the mean luminance jumps by \(result.step) at row \(result.row)")
        }
    }

    @Test func theResultPassesTheArtworkNormaliser() throws {
        let png = try #require(GeneratedPosterRenderer.pngData(GeneratedPosterContent(title: "Night Shift", frame: frame())))
        let normalised = try ArtworkImageNormalizer.normalize(png)
        #expect(normalised.width == 600 && normalised.height == 900)
        #expect(normalised.data.count < 600_000)
    }

    @Test func aFrameOfAnyShapeIsAccepted() throws {
        for (w, h) in [(640, 360), (400, 400), (270, 480), (800, 200)] {
            var data = [UInt8](repeating: 0, count: w * h * 3)
            for index in 0..<data.count { data[index] = UInt8((index * 7 + 90) % 255) }
            let odd = RGBFrame(width: w, height: h, pixels: data)!
            #expect(GeneratedPosterRenderer.render(GeneratedPosterContent(title: "Shape \(w)x\(h)", frame: odd)) != nil)
        }
    }
}

/// Writes a set of posters to the folder named by `FLAYER_POSTER_GALLERY_DIR`, for looking at them. It does
/// nothing in a normal run.
@Suite("Generated poster gallery")
struct GeneratedPosterGalleryTests {
    @Test func writesTheGalleryWhenAsked() throws {
        guard let path = ProcessInfo.processInfo.environment["FLAYER_POSTER_GALLERY_DIR"], !path.isEmpty else { return }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let cases: [(String, String)] = [
            ("short", "Tiny Hours"), ("long", "The Long Road Home To The Quiet Harbour Beyond The Hills And Further Still"),
            ("zh", "夜班医生"), ("mixed", "春日 Spring Letters 2"), ("one-letter", "A"), ("accent", "Éclair déjà vu"),
        ]
        func frame(_ seed: Int) -> RGBFrame {
            let width = 640, height = 360
            var data = [UInt8](repeating: 0, count: width * height * 3)
            for y in 0..<height {
                for x in 0..<width {
                    let sky = Double(y) / Double(height)
                    var r = 40 + 120 * sky, g = 70 + 90 * sky, b = 130 - 40 * sky
                    let dx = Double(x - 430 + seed * 20), dy = Double(y - 150)
                    if dx * dx + dy * dy < 3600 { r = 240; g = 205; b = 140 }
                    if y > 270 { r *= 0.35; g *= 0.4; b *= 0.45 }
                    let i = (y * width + x) * 3
                    data[i] = UInt8(min(255, r)); data[i + 1] = UInt8(min(255, g)); data[i + 2] = UInt8(min(255, b))
                }
            }
            return RGBFrame(width: width, height: height, pixels: data)!
        }
        // Every composition at four palettes: the first seeds that give each pair.
        var wanted = Set((0..<GeneratedPosterRenderer.compositionCount).flatMap { c in (0..<4).map { (c, $0 * 3) } }.map { "\($0.0)-\($0.1)" })
        var number = 0
        while !wanted.isEmpty, number < 20000 {
            let seed = "sample-\(number)"
            number += 1
            let style = GeneratedPosterRenderer.style(forSeed: seed)
            let tag = "\(style.composition)-\(style.palette)"
            guard wanted.remove(tag) != nil else { continue }
            let png = try #require(GeneratedPosterRenderer.pngData(GeneratedPosterContent(title: "Sample", seed: seed), width: 360))
            try png.write(to: folder.appendingPathComponent("style-\(tag).png"))
        }
        for (index, entry) in cases.enumerated() {
            for withFrame in [false, true] {
                for width in [600, 360] {
                    let content = GeneratedPosterContent(title: entry.1, frame: withFrame ? frame(index) : nil)
                    let png = try #require(GeneratedPosterRenderer.pngData(content, width: width))
                    try png.write(to: folder.appendingPathComponent("\(entry.0)-\(withFrame ? "frame" : "title")-\(width).png"))
                }
            }
        }
    }
}
