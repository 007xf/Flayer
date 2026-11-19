import Foundation

/// Converts a frame that is still in its HDR transfer encoding (PQ or HLG, BT.2020 primaries, 16-bit RGB as
/// ffmpeg's `rgb48` conversion leaves it) to an SDR sRGB picture.
///
/// The ffmpeg that is bundled or found on a developer machine has the `tonemap` filter but neither `zscale` nor
/// `libplacebo`, and `colorspace` cannot take PQ or HLG as input, so ffmpeg itself cannot linearise HDR. The
/// frames are small (a few hundred thousand samples), so the whole conversion is done here in floating point:
/// inverse transfer function, mobius tone curve on luminance (the same family ffmpeg's `tonemap=mobius` uses),
/// BT.2020 to BT.709 primaries, sRGB encoding.
public enum PosterHDRConversion {
    public enum Transfer: String, Sendable { case pq, hlg }

    /// Diffuse white of an HDR programme in nits (ITU-R BT.2408).
    static let referenceWhite = 203.0

    /// `peak` is the nominal peak of the programme in nits (1000 when the file does not say).
    public static func toneMap(wide: [UInt16], width: Int, height: Int, transfer: Transfer, peakNits: Double = 1000) -> RGBFrame? {
        guard wide.count == width * height * 3 else { return nil }
        let peak = transfer == .pq ? max(2, min(10_000, peakNits) / referenceWhite) : 1000 / referenceWhite   // HLG: 1000-nit display
        var out = [UInt8](repeating: 0, count: wide.count)
        // sRGB encoding through a table: 4096 entries are plenty for 8-bit output.
        let table: [UInt8] = (0...4096).map { i in UInt8(max(0, min(255, (srgbEncode(Double(i) / 4096) * 255).rounded()))) }
        for p in 0..<(width * height) {
            var r = linear(Double(wide[p * 3]) / 65535, transfer), g = linear(Double(wide[p * 3 + 1]) / 65535, transfer), b = linear(Double(wide[p * 3 + 2]) / 65535, transfer)
            // Luminance of BT.2020 in units of diffuse white.
            let y = 0.2627 * r + 0.6780 * g + 0.0593 * b
            if y > 1e-6 {
                let scale = mobius(y, peak: peak) / y
                r *= scale; g *= scale; b *= scale
            }
            // BT.2020 to BT.709 primaries.
            var r7 = 1.6605 * r - 0.5876 * g - 0.0728 * b
            var g7 = -0.1246 * r + 1.1329 * g - 0.0083 * b
            var b7 = -0.0182 * r - 0.1006 * g + 1.1187 * b
            // Colours outside BT.709 are pulled toward their luminance instead of being clipped per channel.
            let luma = 0.2126 * r7 + 0.7152 * g7 + 0.0722 * b7
            let high = max(r7, max(g7, b7)), low = min(r7, min(g7, b7))
            if high > 1 || low < 0 {
                var t = 0.0
                if high > 1, high > luma { t = max(t, (high - 1) / (high - luma)) }
                if low < 0, luma > low { t = max(t, (0 - low) / (luma - low)) }
                t = min(1, t)
                r7 += (luma - r7) * t; g7 += (luma - g7) * t; b7 += (luma - b7) * t
            }
            out[p * 3] = table[Int(max(0, min(1, r7)) * 4096)]
            out[p * 3 + 1] = table[Int(max(0, min(1, g7)) * 4096)]
            out[p * 3 + 2] = table[Int(max(0, min(1, b7)) * 4096)]
        }
        return RGBFrame(width: width, height: height, pixels: out)
    }

    /// Light relative to diffuse white (1.0 = 203 nits) for an encoded value in 0...1.
    static func linear(_ value: Double, _ transfer: Transfer) -> Double {
        switch transfer {
        case .pq:
            let m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128, c1 = 3424.0 / 4096, c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32
            let p = pow(max(value, 0), 1 / m2)
            let nits = 10_000 * pow(max(p - c1, 0) / (c2 - c3 * p), 1 / m1)
            return nits / referenceWhite
        case .hlg:
            // Inverse OETF (ARIB STD-B67), scene light 0...1, then the system gamma of 1.2 for a 1000-nit display.
            let a = 0.17883277, b = 0.28466892, c = 0.55991073
            let scene = value <= 0.5 ? value * value / 3 : (exp((value - c) / a) + b) / 12
            return pow(scene, 1.2) * 1000 / referenceWhite
        }
    }

    /// Mobius curve: linear below the knee, a smooth roll-off that reaches 1.0 at `peak`.
    static func mobius(_ x: Double, peak: Double, knee: Double = 0.5) -> Double {
        if x <= knee { return x }
        let j = knee
        let a = -j * j * (peak - 1) / (j * j - 2 * j + peak)
        let b = (j * j - 2 * j * peak + peak) / max(peak - 1, 1e-6)
        let scale = (b * b + 2 * b * j + j * j) / (b - a)
        return min(1, scale * (x + a) / (x + b))
    }

    static func srgbEncode(_ v: Double) -> Double {
        v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
    }
}
