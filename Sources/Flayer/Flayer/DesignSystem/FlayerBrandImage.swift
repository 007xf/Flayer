import AppKit
import CoreGraphics
import ImageIO
import SwiftUI

/// The two cuts of the brand mark: the simplified one reads at small sizes, the full one (the glass ribbon with its
/// folds) above them. Both are the project's own artwork, packaged under `Resources/Branding`.
enum FlayerBrandCut: Equatable, CaseIterable {
    case simple, full

    /// The cut for a mark drawn `size` points wide: simplified at 28 pt and below.
    static func cut(forSize size: CGFloat) -> FlayerBrandCut {
        size <= FlayerMetrics.brandSimplifiedMaxSize ? .simple : .full
    }

    var resourceName: String {
        switch self {
        case .simple: return "FlayerMark-Simple"
        case .full: return "FlayerMark-Full"
        }
    }
}

/// Decodes each cut once and keeps the renditions that were asked for: a mark drawn at 40 pt on a 2x screen is an 80 px
/// image made from the 1024 px original by repeated halving, so the picture is never resampled by the view on every draw.
final class FlayerBrandImageStore: @unchecked Sendable {
    static let shared = FlayerBrandImageStore()

    private let lock = NSLock()
    private var sources: [FlayerBrandCut: CGImage] = [:]
    private var missing: Set<FlayerBrandCut> = []
    private var renditions: [String: CGImage] = [:]
    private(set) var decodeCount = 0

    /// Where a cut's file is. Tests replace it to prove the vector fallback.
    var locate: (FlayerBrandCut) -> URL? = { cut in
        FlayerResources.bundle.url(forResource: cut.resourceName, withExtension: "png", subdirectory: "Resources/Branding")
            ?? FlayerResources.bundle.url(forResource: cut.resourceName, withExtension: "png")
    }

    /// The decoded original, or nil when the resource cannot be loaded.
    func source(_ cut: FlayerBrandCut) -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        return sourceLocked(cut)
    }

    private func sourceLocked(_ cut: FlayerBrandCut) -> CGImage? {
        if let image = sources[cut] { return image }
        if missing.contains(cut) { return nil }
        guard let url = locate(cut), let data = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(data, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            missing.insert(cut)
            return nil
        }
        decodeCount += 1
        sources[cut] = image
        return image
    }

    func isAvailable(_ cut: FlayerBrandCut) -> Bool { source(cut) != nil }

    /// The cut at `pixels` pixels square (or the original when that is smaller already).
    func rendition(_ cut: FlayerBrandCut, pixels: Int) -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        guard let original = sourceLocked(cut) else { return nil }
        let target = max(pixels, 1)
        if target >= original.width { return original }
        let key = "\(cut)-\(target)"
        if let cached = renditions[key] { return cached }
        var current = original
        while current.width > target {
            let next = max(target, current.width / 2)
            guard let reduced = Self.resample(current, to: next) else { break }
            current = reduced
        }
        renditions[key] = current
        return current
    }

    /// Forgets everything that was decoded (tests only).
    func reset() {
        lock.lock(); defer { lock.unlock() }
        sources = [:]; missing = []; renditions = [:]; decodeCount = 0
    }

    private static func resample(_ image: CGImage, to side: Int) -> CGImage? {
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return context.makeImage()
    }
}

/// The brand mark as the owner's artwork: no tile behind it, no shadow, no glow. The vector `FlayerBrandMark` is drawn only when
/// the resource cannot be loaded.
struct FlayerBrandImage: View {
    let size: CGFloat
    @Environment(\.displayScale) private var displayScale

    var cut: FlayerBrandCut { FlayerBrandCut.cut(forSize: size) }

    var body: some View {
        let pixels = Int((size * max(displayScale, 1)).rounded(.up))
        Group {
            if let image = FlayerBrandImageStore.shared.rendition(cut, pixels: pixels) {
                Image(decorative: image, scale: CGFloat(image.width) / size).resizable().interpolation(.high)
            } else {
                FlayerBrandMark().fill(FlayerPalette.flameGradient)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
