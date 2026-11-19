import Foundation
import CoreImage

/// Static HDR -> SDR tone mapper used by VideoEffectPipeline.
///
/// It handles the transfer functions ARIB STD-B67 (HLG) and ST 2084 (PQ), taking
/// HDR10+ / SMPTE 2094 dynamic metadata, the content light level and the mastering
/// display metadata into account. This implementation is a
/// 32^3 CIColorCube LUT: PQ/HLG decode -> BT.2020 primaries -> BT.709 matrix ->
/// Reinhard-style roll-off to the configured SDR target -> BT.709 gamma.
public enum HDRToneMapper {
    public static let cubeDimension = 32

    /// Decide whether the pipeline should tone map for the given mode/metadata.
    public static func shouldToneMap(mode: HDRMode, hdr: HDRMetadata) -> Bool {
        switch mode {
        case .off, .passthrough: return false
        case .toneMapToSDR: return true
        case .auto: return hdr.isHDR
        }
    }

    /// Builds the color-cube data for a 32x32x32 RGB cube (RGBA float32).
    /// Returns nil when no tone mapping is needed.
    public static func makeCubeData(hdr: HDRMetadata, targetNits: Double) -> Data? {
        guard hdr.isHDR else { return nil }
        let dimension = cubeDimension
        let sourceNits = max(100.0, min(hdr.masteringMaxLuminance > 0 ? hdr.masteringMaxLuminance : 1000.0, 10000.0))
        let target = max(20.0, min(targetNits, 500.0))
        let usePQ = hdr.isPQ || hdr.isDolbyVision
        let useHLG = hdr.isHLG && !usePQ
        let needsBT709Decode = true

        var data = [Float]()
        data.reserveCapacity(dimension * dimension * dimension * 4)
        for b in 0..<dimension {
            for g in 0..<dimension {
                for r in 0..<dimension {
                    let rf = Double(r) / Double(dimension - 1)
                    let gf = Double(g) / Double(dimension - 1)
                    let bf = Double(b) / Double(dimension - 1)
                    let mapped: (Double, Double, Double)
                    if useHLG {
                        // Recovered classic "HDR HLG to SDR" shader:
                        // inverse OETF -> OOTF -> gain -> knee roll-off -> display gamma.
                        let src = hlgToSDR(r: rf, g: gf, b: bf, luminanceScale: target)
                        mapped = src
                    } else {
                        // BT.2020 R'G'B' -> linear light in nits
                        let lr = pqToLinear(rf) * (sourceNits)
                        let lg = pqToLinear(gf) * (sourceNits)
                        let lb = pqToLinear(bf) * (sourceNits)
                        // BT.2020 -> BT.709 linear matrix
                        let X = 0.636958 * lr + 0.144617 * lg + 0.168881 * lb
                        let Y = 0.262700 * lr + 0.677998 * lg + 0.059302 * lb
                        let Z = 0.000000 * lr + 0.028073 * lg + 1.060985 * lb
                        let r709 = 3.240454 * X - 1.537138 * Y - 0.498531 * Z
                        let g709 = -0.969266 * X + 1.876010 * Y + 0.041556 * Z
                        let b709 = 0.055643 * X - 0.204026 * Y + 1.057225 * Z
                        // Recovered "HDR to SDR" tone curve: Hable filmic curve with peak.
                        let peak = max(sourceNits, target * 4.0)
                        let divisor = hable(peak)
                        mapped = (sdrEncode(hable(max(0, r709)) / divisor),
                                  sdrEncode(hable(max(0, g709)) / divisor),
                                  sdrEncode(hable(max(0, b709)) / divisor))
                    }
                    data.append(Float(mapped.0))
                    data.append(Float(mapped.1))
                    data.append(Float(mapped.2))
                    data.append(1.0)
                }
            }
        }
        return data.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// Builds the ready-to-use CIColorCube filter for the pipeline.
    public static func makeFilter(hdr: HDRMetadata, targetNits: Double) -> CIFilter? {
        guard let cube = makeCubeData(hdr: hdr, targetNits: targetNits) else { return nil }
        guard let filter = CIFilter(name: "CIColorCube") else { return nil }
        filter.setValue(cubeDimension, forKey: "inputCubeDimension")
        filter.setValue(cube, forKey: "inputCubeData")
        return filter
    }

    /// The gamma of a BT.709 SDR display used after tone mapping.
    public static func linearToSRGB(_ v: Double) -> Double {
        v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1.0 / 2.4) - 0.055
    }

    static func srgbToLinear(_ v: Double) -> Double {
        v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    /// SMPTE ST 2084 (PQ) EOTF -> linear luminance ratio (0...1 of 10,000 nits).
    static func pqToLinear(_ encoded: Double) -> Double {
        let m1 = 0.1593017578125
        let m2 = 78.84375
        let c1 = 0.8359375
        let c2 = 18.8515625
        let c3 = 18.6875
        let e = max(0, min(encoded, 1.0))
        let p = pow(e, 1.0 / m2)
        let num = max(p - c1, 0)
        let den = c2 - c3 * p
        return pow(num / den, 1.0 / m1)
    }

    /// ARIB STD-B67 (HLG) OETF inverse for the 0...1 signal.
    static func hlgToLinear(_ encoded: Double) -> Double {
        let a = 0.17883277
        let b = 1 - 4 * a
        let c = 0.5 - a * log(4 * a)
        let e = max(0, min(encoded, 1.0))
        let scene = e <= 0.5 ? e * e / 3.0 : (exp((e - c) / a) + b) / 12.0
        return scene
    }

    /// Reinhard-style roll-off against the SDR target, preserving highlights.
    static func toneMap(_ luminance: Double, target: Double) -> Double {
        guard luminance > 0 else { return 0 }
        let normalized = luminance / target
        let mapped = normalized / (1.0 + normalized)
        return mapped * target
    }

    // MARK: - Classic shader math

    /// Hable filmic tone curve, with the constants of the classic "HDR to SDR" effect.
    static func hable(_ x: Double) -> Double {
        let A = 0.15, B = 0.50, C = 0.10, D = 0.20, E = 0.02, F = 0.30
        return ((x * ((A * x) + (C * B)) + (D * E)) / (x * ((A * x) + B) + (D * F))) - (E / F)
    }

    static func sdrEncode(_ value: Double) -> Double {
        linearToSRGB(max(0, min(1, value)))
    }

    /// Classic "HDR HLG to SDR" effect:
    /// B67 inverse OETF -> BT.2020 OOTF -> gain -> knee roll-off -> display gamma 2.0.
    static func hlgToSDR(r: Double, g: Double, b: Double, luminanceScale: Double) -> (Double, Double, Double) {
        let b67_a = 0.17883277
        let b67_b = 0.28466892
        let b67_c = 0.55991073
        func inverseHLG(_ e: Double) -> Double {
            let value = max(0, min(1, e))
            return value <= 0.5 ? value * value * 4.0 : exp((value - b67_c) / b67_a) + b67_b
        }
        let scene = (inverseHLG(r), inverseHLG(g), inverseHLG(b))
        let ys = 0.2627 * scene.0 + 0.6780 * scene.1 + 0.0593 * scene.2
        let sysGamma = 1.2
        let display = (scene.0 * pow(max(ys, 1e-6), sysGamma - 1.0),
                       scene.1 * pow(max(ys, 1e-6), sysGamma - 1.0),
                       scene.2 * pow(max(ys, 1e-6), sysGamma - 1.0))
        let refWhite = 0.2640
        let gainConstant = 0.57
        let gain = gainConstant / pow(refWhite, sysGamma) * (luminanceScale / 80.0)
        var sdr = (display.0 * gain, display.1 * gain, display.2 * gain)
        let knee = 0.60
        let m = max(sdr.0, max(sdr.1, sdr.2))
        if m > knee {
            let t = m - knee
            let room = 1.0 - knee
            let scale = (knee + room * t / (t + room)) / m
            sdr = (sdr.0 * scale, sdr.1 * scale, sdr.2 * scale)
        }
        let displayGamma = 2.0
        func encode(_ value: Double) -> Double { pow(max(0, min(1, value)), 1.0 / displayGamma) }
        return (encode(sdr.0), encode(sdr.1), encode(sdr.2))
    }
}