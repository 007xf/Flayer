import Foundation
import CoreGraphics

/// An 8-bit RGB picture held in memory (three bytes per pixel, no padding). It is what the frame sampler
/// reads from ffmpeg, what the scorer measures and what the poster renderer draws.
public struct RGBFrame: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let pixels: [UInt8]

    public init?(width: Int, height: Int, pixels: [UInt8]) {
        guard width > 0, height > 0, pixels.count == width * height * 3 else { return nil }
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    /// Parses a binary PPM (`P6`) as written by `ffmpeg -c:v ppm`. 8-bit and 16-bit samples are accepted; 16-bit
    /// samples (big endian) are returned in `wide` when requested, otherwise scaled down to 8 bits.
    public static func parsePPM(_ data: Data, maximumPixels: Int = 16_000_000) -> (frame: RGBFrame?, wide: [UInt16]?, width: Int, height: Int)? {
        var index = data.startIndex
        func token() -> String? {
            while index < data.endIndex {
                let byte = data[index]
                if byte == 0x23 { while index < data.endIndex, data[index] != 0x0A { index = data.index(after: index) } }
                else if byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 { index = data.index(after: index) }
                else { break }
            }
            var bytes: [UInt8] = []
            while index < data.endIndex, bytes.count < 12 {
                let byte = data[index]
                if byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 { break }
                bytes.append(byte)
                index = data.index(after: index)
            }
            return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
        }
        guard token() == "P6", let w = token().flatMap(Int.init), let h = token().flatMap(Int.init),
              let maxValue = token().flatMap(Int.init), w > 0, h > 0, w * h <= maximumPixels, maxValue > 0, maxValue <= 65535 else { return nil }
        index = data.index(after: index)   // exactly one whitespace byte follows the maximum value
        let sampleBytes = maxValue > 255 ? 2 : 1
        let count = w * h * 3
        guard data.distance(from: index, to: data.endIndex) >= count * sampleBytes else { return nil }
        let body = data[index..<data.index(index, offsetBy: count * sampleBytes)]
        if sampleBytes == 1 {
            var pixels = [UInt8](body)
            if maxValue != 255 { pixels = pixels.map { UInt8(min(255, Int($0) * 255 / maxValue)) } }
            return (RGBFrame(width: w, height: h, pixels: pixels), nil, w, h)
        }
        var wide = [UInt16](repeating: 0, count: count)
        var offset = body.startIndex
        for i in 0..<count {
            wide[i] = UInt16(body[offset]) << 8 | UInt16(body[body.index(after: offset)])
            offset = body.index(offset, offsetBy: 2)
        }
        return (nil, wide, w, h)
    }

    /// The picture as a CGImage in sRGB.
    public var cgImage: CGImage? {
        let provider = CGDataProvider(data: Data(rgbaBytes) as CFData)
        return provider.flatMap {
            CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                    provider: $0, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
    }

    var rgbaBytes: [UInt8] {
        var out = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            out[i * 4] = pixels[i * 3]; out[i * 4 + 1] = pixels[i * 3 + 1]; out[i * 4 + 2] = pixels[i * 3 + 2]
        }
        return out
    }

    /// A copy with the given pixel rectangle only.
    public func cropped(x: Int, y: Int, width w: Int, height h: Int) -> RGBFrame? {
        guard x >= 0, y >= 0, w > 0, h > 0, x + w <= width, y + h <= height else { return nil }
        var out = [UInt8](); out.reserveCapacity(w * h * 3)
        for row in y..<(y + h) {
            let start = (row * width + x) * 3
            out.append(contentsOf: pixels[start..<(start + w * 3)])
        }
        return RGBFrame(width: w, height: h, pixels: out)
    }

    /// Removes black bars (letterbox and pillarbox): rows and columns at the edges whose brightest pixel is nearly
    /// black. At most 40 % of each side is removed; a frame that is black all over is returned unchanged.
    public func croppingBlackBars(threshold: UInt8 = 40) -> RGBFrame {
        func rowIsBar(_ row: Int) -> Bool {
            let start = row * width * 3
            var i = start
            while i < start + width * 3 { if pixels[i] > threshold || pixels[i + 1] > threshold || pixels[i + 2] > threshold { return false }; i += 3 }
            return true
        }
        func columnIsBar(_ column: Int, rows: ClosedRange<Int>) -> Bool {
            for row in rows {
                let i = (row * width + column) * 3
                if pixels[i] > threshold || pixels[i + 1] > threshold || pixels[i + 2] > threshold { return false }
            }
            return true
        }
        let maxRows = Int(Double(height) * 0.4), maxColumns = Int(Double(width) * 0.4)
        var top = 0, bottom = 0, left = 0, right = 0
        while top < maxRows, rowIsBar(top) { top += 1 }
        while bottom < maxRows, rowIsBar(height - 1 - bottom) { bottom += 1 }
        let rows = top...(height - 1 - bottom)
        while left < maxColumns, columnIsBar(left, rows: rows) { left += 1 }
        while right < maxColumns, columnIsBar(width - 1 - right, rows: rows) { right += 1 }
        // Black all over (or bars that meet in the middle): nothing to crop to.
        if top >= maxRows && bottom >= maxRows { return self }
        if left >= maxColumns && right >= maxColumns { return self }
        // Ignore one or two stray lines: only real bars are worth a crop.
        if top < 3 { top = 0 }
        if bottom < 3 { bottom = 0 }
        if left < 3 { left = 0 }
        if right < 3 { right = 0 }
        guard top + bottom + left + right > 0 else { return self }
        return cropped(x: left, y: top, width: width - left - right, height: height - top - bottom) ?? self
    }
}

/// How good a candidate frame is as the picture on a poster.
public struct FrameScore: Equatable, Sendable {
    public enum Rejection: String, Sendable { case nearBlack, nearWhite, nearUniform }
    public var meanLuma: Double
    public var contrast: Double
    public var saturation: Double
    public var sharpness: Double
    /// Share of the pixels that fall in the most populated of 16 brightness bins.
    public var dominantBin: Double
    public var rejection: Rejection?
    public var value: Double

    public var isAcceptable: Bool { rejection == nil }
}

/// Scores a frame: rejects near-black, near-white and near-uniform frames, otherwise prefers contrast, colour
/// and sharpness, with a mild preference for mid exposure. Pure arithmetic, deterministic.
public enum PosterFrameScorer {
    public static func score(_ frame: RGBFrame) -> FrameScore {
        let w = frame.width, h = frame.height
        let count = w * h
        var luma = [Float](repeating: 0, count: count)
        var sum = 0.0, saturation = 0.0
        var bins = [Int](repeating: 0, count: 16)
        frame.pixels.withUnsafeBufferPointer { p in
            for i in 0..<count {
                let r = Float(p[i * 3]) / 255, g = Float(p[i * 3 + 1]) / 255, b = Float(p[i * 3 + 2]) / 255
                let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
                luma[i] = y
                sum += Double(y)
                let hi = max(r, max(g, b)), lo = min(r, min(g, b))
                saturation += hi > 0.02 ? Double((hi - lo) / hi) : 0
                bins[min(15, Int(y * 16))] += 1
            }
        }
        let mean = sum / Double(count)
        var variance = 0.0
        for y in luma { let d = Double(y) - mean; variance += d * d }
        let contrast = (variance / Double(count)).squareRoot()
        // Mean gradient magnitude on the luma plane: edges are what sharp pictures have.
        var gradient = 0.0
        if w > 2, h > 2 {
            for row in 1..<(h - 1) {
                for column in 1..<(w - 1) {
                    let i = row * w + column
                    let gx = luma[i + 1] - luma[i - 1], gy = luma[i + w] - luma[i - w]
                    gradient += Double((gx * gx + gy * gy).squareRoot())
                }
            }
            gradient /= Double((w - 2) * (h - 2))
        }
        let dominant = Double(bins.max() ?? 0) / Double(count)
        let sat = saturation / Double(count)
        var rejection: FrameScore.Rejection?
        if mean < 0.07 { rejection = .nearBlack }
        else if mean > 0.93 { rejection = .nearWhite }
        else if contrast < 0.035 || dominant > 0.92 { rejection = .nearUniform }
        let exposure = max(0, 1 - abs(mean - 0.45) / 0.45)
        let value = 0.35 * min(contrast / 0.25, 1) + 0.25 * min(sat / 0.5, 1) + 0.25 * min(gradient / 0.06, 1) + 0.15 * exposure
        return FrameScore(meanLuma: mean, contrast: contrast, saturation: sat, sharpness: gradient, dominantBin: dominant, rejection: rejection, value: value)
    }
}
