import SwiftUI

/// The outline of the word "Flayer" at one optical size, as written by `scripts/generate-wordmark.swift` into
/// `FlayerWordmarkOutline.swift`. Coordinates are in a unit square whose height is the font's line box; see that file's header.
struct FlayerWordmarkData: Equatable {
    /// Width of the word.
    let advance: Double
    /// Distance from the top of the line box to the baseline.
    let baseline: Double
    /// Height of the capital F above the baseline.
    let capHeight: Double
    let xHeight: Double
    /// The line box (ascent plus descent) in em: the unit square's height in units of type size.
    let lineBox: Double
    /// 0 move, 1 line, 2 quadratic curve, 3 cubic curve, 4 close.
    let ops: [Int]
    /// The points of the operations, in order, as x, y pairs.
    let points: [Double]

    /// Width over height of the line box.
    var aspect: Double { advance }

    /// The outline drawn into `rect`: the unit square's height becomes the rectangle's height, the width follows.
    func path(in rect: CGRect) -> Path {
        let scale = rect.height
        var path = Path()
        var index = 0
        func point() -> CGPoint {
            defer { index += 2 }
            return CGPoint(x: rect.minX + points[index] * scale, y: rect.minY + points[index + 1] * scale)
        }
        for op in ops {
            switch op {
            case 0: path.move(to: point())
            case 1: path.addLine(to: point())
            case 2:
                let control = point()
                path.addQuadCurve(to: point(), control: control)
            case 3:
                let first = point(), second = point()
                path.addCurve(to: point(), control1: first, control2: second)
            default: path.closeSubpath()
            }
        }
        return path
    }
}

/// The two cuts: the small one (optical size 27) for the sidebar and the launch moment, which flies the sidebar's own, and the large one
/// (144) for About.
enum FlayerWordmarkCut: Equatable, CaseIterable {
    case small, large

    var data: FlayerWordmarkData { self == .small ? .small : .large }
}

/// The wordmark's shape: fills its rectangle's height with the line box, so it is as wide as `FlayerWordmark` makes the frame.
struct FlayerWordmarkShape: Shape {
    var cut: FlayerWordmarkCut = .small

    func path(in rect: CGRect) -> Path { cut.data.path(in: rect) }
}

/// "Flayer" in the brand gradient (or in the text colour, beside the mark in the sidebar), drawn from vector outlines (no font is involved). Sized by the height of a capital
/// letter: the frame is the line box of the font, so the ascender of the l and the descender of the y have room.
struct FlayerWordmark: View {
    var cut: FlayerWordmarkCut = .small
    var capHeight: CGFloat
    /// Drawn in the text colour; the mark next to it keeps the brand's.
    var isPlain = false

    /// The cap height of a size of type in a cut: the wordmark "at the height of 27 pt type" has this cap height.
    static func capHeight(typeSize: CGFloat, cut: FlayerWordmarkCut) -> CGFloat {
        typeSize * CGFloat(cut.data.capHeight * cut.data.lineBox)
    }

    /// Height of the line box, which is the height of the frame.
    var boxHeight: CGFloat { capHeight / CGFloat(cut.data.capHeight) }
    var boxWidth: CGFloat { boxHeight * CGFloat(cut.data.advance) }

    var body: some View {
        FlayerWordmarkShape(cut: cut)
            .fill(isPlain ? AnyShapeStyle(FlayerPalette.textPrimary) : AnyShapeStyle(FlayerPalette.flameGradient))
            .frame(width: boxWidth, height: boxHeight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Flayer")
            .accessibilityAddTraits(.isImage)
    }
}
