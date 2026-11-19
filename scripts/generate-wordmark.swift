#!/usr/bin/env swift
// Generates the vector outline of the word "Flayer" that the application draws as its wordmark.
//
//     swift scripts/generate-wordmark.swift --font <path to Fraunces-Italic[SOFT,WONK,opsz,wght].ttf> [--out <file>]
//
// The word is set in Fraunces Italic (SIL Open Font License 1.1) at weight 700, once at optical size 27 (the small cut, for
// the sidebar) and once at optical size 144 (the large cut, for the launch moment, the first-launch screen and About). The
// other axes (SOFT, WONK) stay at the font's defaults. Core Text lays the word out with the font's own spacing and kerning;
// each glyph's outline is read back as a path and written into a Swift file (the file the committed
// `FlayerWordmarkOutline.swift` is). The font file is never committed and never shipped: only these outlines are.
//
// The script refuses a font file whose SHA-256 is not the pinned one. Without --out the Swift source goes to standard output.
// Core Text and CryptoKit only: no third-party dependency.
import CoreText
import CryptoKit
import Foundation

// MARK: Pinned source

let fontFileName = "Fraunces-Italic[SOFT,WONK,opsz,wght].ttf"
let fontRepository = "https://github.com/google/fonts"
let fontPath = "ofl/fraunces/Fraunces-Italic[SOFT,WONK,opsz,wght].ttf"
let fontCommit = "4024282d9b0cffcdb8e3024560862746178d741f"
let fontAddress = "https://raw.githubusercontent.com/google/fonts/4024282d9b0cffcdb8e3024560862746178d741f/ofl/fraunces/Fraunces-Italic%5BSOFT%2CWONK%2Copsz%2Cwght%5D.ttf"
let fontSHA256 = "b24448c43702fac4ee856781d461a0dfba8d8e594b6e8e190234b75fed2c0e01"
let word = "Flayer"
let weight = 700.0
let cuts: [(name: String, opticalSize: Double)] = [("small", 27), ("large", 144)]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("generate-wordmark: " + message + "\n").utf8))
    exit(2)
}

// MARK: Arguments

var fontURL: URL?
var outURL: URL?
var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
    let flag = arguments.removeFirst()
    switch flag {
    case "--font":
        guard !arguments.isEmpty else { fail("--font needs a path") }
        fontURL = URL(fileURLWithPath: (arguments.removeFirst() as NSString).expandingTildeInPath)
    case "--out":
        guard !arguments.isEmpty else { fail("--out needs a path") }
        outURL = URL(fileURLWithPath: (arguments.removeFirst() as NSString).expandingTildeInPath)
    default:
        fail("unknown argument \(flag)\nusage: swift scripts/generate-wordmark.swift --font <font file> [--out <file>]")
    }
}
guard let fontURL else { fail("--font <font file> is required") }
guard let data = try? Data(contentsOf: fontURL) else { fail("cannot read \(fontURL.lastPathComponent)") }
let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
guard digest == fontSHA256 else { fail("the font file's SHA-256 is \(digest), not the pinned \(fontSHA256); refusing it") }

// MARK: Outline

guard let provider = CGDataProvider(data: data as CFData), let baseFont = CGFont(provider) else { fail("Core Graphics cannot read the font") }

/// The font's own default for every axis, by name. Every axis is named explicitly when a cut is made: Core Text leaves an axis
/// that a descriptor does not name at a value of its own choosing (it gave SOFT 100 here), and reports the variation unreliably.
let axisDefaults: [String: Double] = {
    guard let axes = baseFont.variationAxes as? [[String: Any]] else { fail("the font has no variation axes") }
    var result: [String: Double] = [:]
    for axis in axes {
        guard let name = axis[CGFont.variationAxisName as String] as? String, let value = (axis[CGFont.variationAxisDefaultValue as String] as? NSNumber)?.doubleValue else {
            fail("an axis has no name or default")
        }
        result[name] = value
    }
    return result
}()
let weightAxis = "Weight", opticalAxis = "Optical Size"
guard axisDefaults[weightAxis] != nil, axisDefaults[opticalAxis] != nil else { fail("the font lacks the Weight or Optical Size axis (has \(axisDefaults.keys.sorted()))") }
let otherAxes = axisDefaults.filter { $0.key != weightAxis && $0.key != opticalAxis }

/// Path commands as operation codes and flat point lists: 0 move (1 point), 1 line (1), 2 quadratic (2), 3 cubic (3), 4 close (0).
struct Outline {
    var ops: [Int] = []
    var points: [Double] = []
}

struct Cut {
    var name: String
    var advance: Double
    var baseline: Double
    var capHeight: Double
    var xHeight: Double
    var lineBox: Double
    var glyphCount: Int
    var outline: Outline
}

func number(_ value: Double) -> String {
    let rounded = (value * 10000).rounded() / 10000
    let text = String(rounded == 0 ? 0 : rounded)
    return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
}

func makeCut(name: String, opticalSize: Double) -> Cut {
    var variations = axisDefaults
    variations[weightAxis] = weight
    variations[opticalAxis] = opticalSize
    guard let varied = baseFont.copy(withVariations: variations as CFDictionary) else { fail("the variation was refused for the \(name) cut") }
    func check(_ font: CTFont, _ what: String) {
        let applied = (CTFontCopyGraphicsFont(font, nil).variations as? [String: Double]) ?? [:]
        guard applied == variations else { fail("\(what) of the \(name) cut has the axes \(applied), not \(variations)") }
    }
    // Core Text sets the optical size of a variable font from the point size, whatever the variation says, so the font is made
    // at a size equal to the optical size wanted; only ratios are kept, so the size itself does not matter.
    let size = opticalSize
    let font = CTFontCreateWithGraphicsFont(varied, CGFloat(size), nil, nil)
    check(font, "the font")

    let attributed = NSAttributedString(string: word, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
    let line = CTLineCreateWithAttributedString(attributed)
    let ascent = Double(CTFontGetAscent(font)), descent = Double(CTFontGetDescent(font))
    let box = ascent + descent
    let advance = Double(CTLineGetTypographicBounds(line, nil, nil, nil))
    var outline = Outline()
    var glyphCount = 0
    for run in CTLineGetGlyphRuns(line) as! [CTRun] {
        let count = CTRunGetGlyphCount(run)
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
        CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
        let attributes = CTRunGetAttributes(run) as NSDictionary
        let runFont = attributes[kCTFontAttributeName as String] as! CTFont
        check(runFont, "a run's font")
        for index in 0..<count {
            glyphCount += 1
            var transform = CGAffineTransform(translationX: positions[index].x, y: positions[index].y)
            guard let path = CTFontCreatePathForGlyph(runFont, glyphs[index], &transform) else { continue }
            func put(_ point: CGPoint) {
                outline.points.append((Double(point.x)) / box)
                outline.points.append((ascent - Double(point.y)) / box)
            }
            path.applyWithBlock { pointer in
                let element = pointer.pointee
                let p = element.points
                switch element.type {
                case .moveToPoint: outline.ops.append(0); put(p[0])
                case .addLineToPoint: outline.ops.append(1); put(p[0])
                case .addQuadCurveToPoint: outline.ops.append(2); put(p[0]); put(p[1])
                case .addCurveToPoint: outline.ops.append(3); put(p[0]); put(p[1]); put(p[2])
                case .closeSubpath: outline.ops.append(4)
                @unknown default: break
                }
            }
        }
    }
    // Cap height and x-height are measured on the glyphs ("F" has a flat top, "x" a flat top and bottom), not read from the
    // font's tables, which hold one value for every optical size.
    func inkHeight(_ character: Character) -> Double {
        var unit = Array(String(character).utf16)
        var glyph = [CGGlyph](repeating: 0, count: unit.count)
        guard CTFontGetGlyphsForCharacters(font, &unit, &glyph, unit.count) else { fail("the font has no glyph for \(character)") }
        return Double(CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyph, nil, glyph.count).maxY)
    }
    return Cut(name: name, advance: advance / box, baseline: ascent / box, capHeight: inkHeight("F") / box,
               xHeight: inkHeight("x") / box, lineBox: box / size, glyphCount: glyphCount, outline: outline)
}

// MARK: Output

var text = """
// GENERATED by scripts/generate-wordmark.swift. Do not edit by hand: change the script and run it again.
//
// The outline of the word "\(word)" in Fraunces Italic (variable font), weight \(Int(weight)), at two optical sizes. Only the outline is
// kept; the font file is neither committed nor shipped.
//   Font:        \(fontFileName)
//   Repository:  \(fontRepository) (\(fontPath))
//   Commit:      \(fontCommit)
//   Download:    \(fontAddress)
//   SHA-256:     \(fontSHA256)
//   Licence:     SIL Open Font License 1.1, Copyright 2018 The Fraunces Project Authors (https://github.com/undercasetype/Fraunces)
//   Axes:        wght \(Int(weight)); opsz 27 (small) and 144 (large); the other axes (\(otherAxes.sorted { $0.key < $1.key }.map { "\($0.key) \(Int($0.value))" }.joined(separator: ", "))) named explicitly at the font's own defaults.
//   Layout:      Core Text (the font made at a point size equal to its optical size), the font's own advances and kerning, no added tracking.
//   Coordinates: a unit square whose height is the font's line box (ascent plus descent): x runs right from the pen origin,
//                y runs down from the top of the line box; `baseline`, `capHeight` and `xHeight` are in the same unit,
//                `advance` is the width of the word and `lineBox` is the line box in em (to turn a type size into a scale).
//   Operations:  0 move, 1 line, 2 quadratic curve, 3 cubic curve, 4 close; `points` holds their points in order as x, y pairs.

extension FlayerWordmarkData {

"""
for (index, spec) in cuts.enumerated() {
    let cut = makeCut(name: spec.name, opticalSize: spec.opticalSize)
    text += """
        /// The \(spec.name) cut: optical size \(Int(spec.opticalSize)), \(cut.glyphCount) glyphs.
        static let \(cut.name) = FlayerWordmarkData(
            advance: \(number(cut.advance)), baseline: \(number(cut.baseline)), capHeight: \(number(cut.capHeight)), xHeight: \(number(cut.xHeight)), lineBox: \(number(cut.lineBox)),
            ops: [\(cut.outline.ops.map(String.init).joined(separator: ", "))],
            points: [\(cut.outline.points.map(number).joined(separator: ", "))])

    """
    if index < cuts.count - 1 { text += "\n" }
}
text += "}\n"

if let outURL {
    do { try text.write(to: outURL, atomically: true, encoding: .utf8) } catch { fail("cannot write \(outURL.path): \(error.localizedDescription)") }
} else {
    print(text, terminator: "")
}
