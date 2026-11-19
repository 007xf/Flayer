import CoreImage
import Foundation
import Metal
import Testing
@testable import Flayer

/// bt601To709 is a Flayer original written from the ITU-R definitions: R'G'B' is decoded to Y'CbCr
/// with the BT.601 luma coefficients and re-encoded with the BT.709 ones. The Metal layer is rendered
/// and compared with the analytic matrix; the GLSL layer is compared in the gated mpv test.
@Suite("BT.601 to BT.709 matrix")
struct BT601To709Tests {
    private nonisolated static let metal = MTLCreateSystemDefaultDevice() != nil

    /// The analytic result for normalised R'G'B', clamped to the displayable range.
    static func analytic(_ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
        let (kr6, kb6) = (0.299, 0.114), (kr7, kb7) = (0.2126, 0.0722)
        let kg6 = 1 - kr6 - kb6, kg7 = 1 - kr7 - kb7
        let y = kr6 * rgb.0 + kg6 * rgb.1 + kb6 * rgb.2
        let pb = (rgb.2 - y) / (2 * (1 - kb6)), pr = (rgb.0 - y) / (2 * (1 - kr6))
        let r = y + 2 * (1 - kr7) * pr, b = y + 2 * (1 - kb7) * pb
        let g = (y - kr7 * r - kb7 * b) / kg7
        func clamp(_ v: Double) -> Double { min(max(v, 0), 1) }
        return (clamp(r), clamp(g), clamp(b))
    }

    static let colours: [(Double, Double, Double)] = [
        (0, 0, 0), (1, 1, 1), (0.5, 0.5, 0.5), (0.2, 0.2, 0.2), (0.9, 0.9, 0.9),
        (0.7, 0.3, 0.2), (0.2, 0.6, 0.3), (0.3, 0.3, 0.8), (0.6, 0.5, 0.4), (0.8, 0.7, 0.6),
        (0.4, 0.55, 0.5), (0.25, 0.35, 0.65), (0.9, 0.5, 0.1), (0.1, 0.4, 0.45), (0.75, 0.2, 0.55),
        (1, 0, 0), (0, 1, 0), (0, 0, 1),
    ]

    @Test(.enabled(if: metal))
    func metalLayerMatchesTheAnalyticMatrixWithinOneCode() throws {
        let library = try MetalEffectLibrary()
        let effect = try #require(MetalEffectLibrary.builtin(id: "bt601To709"))
        let space = library.colorSpace
        let count = Self.colours.count
        var input = [UInt8](repeating: 255, count: count * 4)
        for (i, c) in Self.colours.enumerated() {
            input[i * 4] = UInt8((c.0 * 255).rounded()); input[i * 4 + 1] = UInt8((c.1 * 255).rounded()); input[i * 4 + 2] = UInt8((c.2 * 255).rounded())
        }
        let image = CIImage(bitmapData: Data(input), bytesPerRow: count * 4, size: CGSize(width: count, height: 1),
                            format: .RGBA8, colorSpace: space)
        let output = try library.render(effect: effect, input: image)
        let context = CIContext(options: [.workingColorSpace: space, .outputColorSpace: space])
        var pixels = [UInt8](repeating: 0, count: count * 4)
        context.render(output, toBitmap: &pixels, rowBytes: count * 4, bounds: CGRect(x: 0, y: 0, width: count, height: 1),
                       format: .RGBA8, colorSpace: space)
        for i in 0..<count {
            // The input bytes are what the shader sees; the analytic matrix is applied to them.
            let seen = (Double(input[i * 4]) / 255, Double(input[i * 4 + 1]) / 255, Double(input[i * 4 + 2]) / 255)
            let want = Self.analytic(seen)
            let got = (Double(pixels[i * 4]) / 255, Double(pixels[i * 4 + 1]) / 255, Double(pixels[i * 4 + 2]) / 255)
            let tolerance = 1.0 / 255 + 1e-6
            #expect(abs(got.0 - want.0) <= tolerance && abs(got.1 - want.1) <= tolerance && abs(got.2 - want.2) <= tolerance,
                    "colour \(i) \(seen): got \(got), want \(want)")
        }
    }

    @Test func neutralGreysAreUnchangedAndTheMatrixIsNotTheIdentity() {
        for v in stride(from: 0.0, through: 1.0, by: 0.125) {
            let out = Self.analytic((v, v, v))
            #expect(abs(out.0 - v) < 1e-12 && abs(out.1 - v) < 1e-12 && abs(out.2 - v) < 1e-12)
        }
        let red = Self.analytic((0.7, 0.3, 0.2))
        #expect(abs(red.0 - 0.7) > 0.01, "A saturated colour changes")
    }
}
