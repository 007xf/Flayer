import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import Flayer

/// Helpers shared by the artwork tests. Everything is generated in code or with
/// ffmpeg test sources; no third-party picture or film exists in the tests.
enum ArtworkTestSupport {
    static func scratchFolder(_ label: String = "artwork") throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-\(label)-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static var ffmpeg: URL? { BackendToolLocator.executable("ffmpeg") }
    static var ffprobe: URL? { BackendToolLocator.executable("ffprobe") }
    static var hasFFmpeg: Bool { ffmpeg != nil && ffprobe != nil }

    /// Draws a deterministic gradient with a block pattern so that it has contrast and colour.
    static func drawnImage(width: Int, height: Int, seed: Int = 0, alpha: Bool = false) -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        let info = alpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)!
        let hue = CGFloat((seed * 37) % 360) / 360
        let top = NSColor(hue: hue, saturation: 0.7, brightness: 0.9, alpha: 1).cgColor
        let bottom = NSColor(hue: (hue + 0.4).truncatingRemainder(dividingBy: 1), saturation: 0.8, brightness: 0.3, alpha: 1).cgColor
        let gradient = CGGradient(colorsSpace: space, colors: [top, bottom] as CFArray, locations: [0, 1])!
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: CGFloat(height)), end: .zero, options: [])
        context.setFillColor(NSColor.white.cgColor)
        let block = max(4, min(width, height) / 8)
        for row in 0..<8 where row % 2 == 0 {
            for column in 0..<8 where (row + column + seed) % 3 == 0 {
                context.fill(CGRect(x: column * block, y: row * block, width: block, height: block))
            }
        }
        return context.makeImage()!
    }

    /// A flat grey picture of any size (one byte per pixel in memory), encoded as JPEG: small on disk, huge in pixels.
    static func flatJPEG(width: Int, height: Int) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return encode(context.makeImage()!, type: .jpeg)
    }

    static func encode(_ image: CGImage, type: UTType, properties: [CFString: Any] = [:]) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    static func jpeg(width: Int = 400, height: Int = 600, seed: Int = 1, properties: [CFString: Any] = [:]) -> Data {
        encode(drawnImage(width: width, height: height, seed: seed), type: .jpeg, properties: properties)
    }

    static func png(width: Int = 400, height: Int = 600, seed: Int = 1, alpha: Bool = false) -> Data {
        encode(drawnImage(width: width, height: height, seed: seed, alpha: alpha), type: .png)
    }

    /// Generates a short test clip with an ffmpeg lavfi source. `extra` goes between input and output.
    @discardableResult
    static func makeVideo(at url: URL, seconds: Double = 3, size: String = "320x240", codec: String = "mpeg4",
                          extraInputs: [String] = [], extra: [String] = []) async throws -> URL {
        guard let ffmpeg else { throw ArtworkTestError.noFFmpeg }
        var arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=\(size):rate=10:duration=\(seconds)"]
        arguments += extraInputs
        arguments += ["-c:v", codec, "-pix_fmt", "yuv420p"] + extra + [url.path]
        let result = try await BackendProcess.run(executable: ffmpeg, arguments: arguments, timeout: 60)
        guard result.status == 0 else { throw ArtworkTestError.ffmpegFailed(String(decoding: result.stderr, as: UTF8.self)) }
        return url
    }
}

enum ArtworkTestError: Error { case noFFmpeg, ffmpegFailed(String) }
