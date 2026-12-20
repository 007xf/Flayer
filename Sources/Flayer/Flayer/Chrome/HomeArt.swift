import AppKit
import CoreImage
import SwiftUI

extension FlayerMetrics {
    /// Decode width of the posters on the home screen (a 168 pt tile on a 2x screen needs 336 px; one width for every use keeps one decode per file).
    static let posterPixelWidth = 324
}

/// What a view that shows a title's poster knows about it: the picture (nil until the first one arrives), a small blurred copy for
/// the hero's ground and the colour wash (already graded: see `HomeBackdrop`), the exposure that grading used, and where the picture
/// came from (a poster the user chose can be given up again).
struct HomeArt {
    var image: NSImage?
    var backdrop: NSImage?
    /// The gain the backdrop was graded with (1 when there is none): the hero's sharp artwork is pulled down by the same amount when
    /// the poster is bright.
    var exposure: Double = 1
    var source: ArtworkSource?

    private var hasUserPoster: Bool { source == .user }

    /// Locked means a poster the user chose or a hand match (0.7.0): either one makes 恢复自动海报 available.
    func isLocked(_ title: HomeTitle) -> Bool { hasUserPoster || title.isUserLocked }

    /// The groups of a tile's menu (wall tile, hero poster and hero strip, both the context menu and the menu key).
    func menuGroups(for title: HomeTitle, canAddToSeries: Bool) -> [[HomeTitleAction]] {
        HomeTitleAction.groups(for: title, isLocked: isLocked(title), canAddToSeries: canAddToSeries)
    }

    @MainActor
    func menuGroups(for title: HomeTitle, home: FlayerHomeService) -> [[HomeTitleAction]] {
        menuGroups(for: title, canAddToSeries: HomeTitleActions.canAddToSeries(title, home: home))
    }

    /// What a view shows in its first frame for `title`: the poster when it is already in the memory cache (then there is no
    /// placeholder and no fade), otherwise nothing, and the placeholder stands until the picture has been read or made.
    @MainActor
    static func start(for title: HomeTitle, posters: FlayerPosterStore, pixelWidth: Int = FlayerMetrics.posterPixelWidth) -> Start {
        guard let update = posters.cachedUpdate(for: title, pixelWidth: pixelWidth) else {
            return Start(art: HomeArt(), showsPlaceholder: true, transitions: true)
        }
        return Start(art: HomeArt(image: update.image, source: update.source), showsPlaceholder: false, transitions: false)
    }

    /// The hero's art when the poster and its graded copy are both in memory (no work), otherwise nil.
    @MainActor
    static func cachedHero(_ title: HomeTitle?, posters: FlayerPosterStore, pixelWidth: Int = FlayerMetrics.posterPixelWidth) -> HomeArt? {
        guard let title, let update = posters.cachedUpdate(for: title, pixelWidth: pixelWidth),
              let graded = HomeBackdrop.cachedResult(for: update.image) else { return nil }
        return HomeArt(image: update.image, backdrop: graded.image, exposure: graded.gain, source: update.source)
    }

    struct Start {
        let art: HomeArt
        /// The first frame draws the placeholder (the poster is not in memory).
        let showsPlaceholder: Bool
        /// The picture fades in when it arrives; false when it is there from the first frame.
        let transitions: Bool
    }
}

/// The blurred backdrops of the home screen. A poster is drawn into a picture about a hundred pixels wide with high-quality
/// interpolation and blurred there with a real Gaussian (Core Image); the view stretches that with high-quality interpolation, so
/// no block or step of the small copy shows at 2x, and the picture photographs the same offscreen as on screen. The small copy is
/// also graded once: its colours are raised in saturation and its mean luminance is brought to a target, so that a dark poster
/// becomes a visible field of colour and a white one is pulled down. Both are done off the main actor and cached per picture.
enum HomeBackdrop {
    /// The graded small copy and the gain that was applied to it.
    struct Result: @unchecked Sendable {
        let image: NSImage
        let gain: Double
    }

    /// The small copy, blurred and ungraded.
    nonisolated static func make(from image: NSImage, pixels: Int = FlayerMetrics.homeBackdropPixels) -> NSImage? {
        draw(image, pixels: pixels).flatMap(blurred)?.image
    }

    /// The small copy graded: saturation raised, exposure normalised to `homeBackdropTargetLuminance` (gain clamped).
    nonisolated static func prepare(from image: NSImage, pixels: Int = FlayerMetrics.homeBackdropPixels) -> Result? {
        guard let drawn = draw(image, pixels: pixels).flatMap(blurred) else { return nil }
        let count = drawn.width * drawn.height
        guard count > 0 else { return nil }
        // Pixels are premultiplied RGBA; the poster is opaque in practice, and a transparent one is un-premultiplied for the mean.
        var sum = 0.0
        drawn.forEachPixel { r, g, b in sum += luma(r, g, b) }
        let gain = gain(forMean: sum / Double(count))
        drawn.mapPixels { r, g, b in grade(r, g, b, gain: gain) }
        guard let graded = drawn.makeImage() else { return nil }
        return Result(image: NSImage(cgImage: graded, size: NSSize(width: drawn.width, height: drawn.height)), gain: gain)
    }

    private final class CachedResult { let value: Result; init(_ value: Result) { self.value = value } }
    nonisolated(unsafe) private static let cache = NSCache<NSImage, CachedResult>()

    /// The graded copy of a picture when `prepareOffMain` has made it before (no work).
    static func cachedResult(for image: NSImage) -> Result? { cache.object(forKey: image)?.value }

    /// `prepare` on a background thread, for the views. The result is cached per picture: the hero and the colour wash share it, and
    /// a picture that comes back is not blurred and graded again.
    static func prepareOffMain(_ image: NSImage) async -> Result? {
        if let cached = cache.object(forKey: image) { return cached.value }
        struct Box: @unchecked Sendable { let image: NSImage }
        let box = Box(image: image)
        let result = await Task.detached(priority: .userInitiated) { prepare(from: box.image) }.value
        if let result { cache.setObject(CachedResult(result), forKey: image) }
        return result
    }

    /// One Core Image context for every blur (it is thread-safe and expensive to make).
    nonisolated(unsafe) private static let imageContext = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                                              .outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])

    /// The bitmap run through a Gaussian blur of `homeBackdropBlur` pixels. The edges are extended before the blur, so the picture
    /// does not darken towards its border, and the result keeps the size of the input.
    private nonisolated static func blurred(_ bitmap: Bitmap) -> Bitmap? {
        guard let cg = bitmap.makeImage() else { return nil }
        let extent = CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height)
        let blurredImage = CIImage(cgImage: cg).clampedToExtent().applyingGaussianBlur(sigma: FlayerMetrics.homeBackdropBlur).cropped(to: extent)
        guard let out = imageContext.createCGImage(blurredImage, from: extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!),
              let context = CGContext(data: nil, width: bitmap.width, height: bitmap.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(out, in: CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height))
        return Bitmap(context: context, width: bitmap.width, height: bitmap.height)
    }

    /// Rec. 709 luma of sRGB-encoded components (0...1).
    nonisolated static func luma(_ r: Double, _ g: Double, _ b: Double) -> Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }

    /// The gain that brings a picture of mean luminance `mean` to the target, within the clamp.
    nonisolated static func gain(forMean mean: Double) -> Double {
        min(max(FlayerMetrics.homeBackdropTargetLuminance / max(mean, 0.001), FlayerMetrics.homeBackdropGainRange.lowerBound),
            FlayerMetrics.homeBackdropGainRange.upperBound)
    }

    /// One pixel: saturation raised about its own luma, then the gain, clamped to 0...1.
    nonisolated static func grade(_ r: Double, _ g: Double, _ b: Double, gain: Double) -> (Double, Double, Double) {
        let y = luma(r, g, b), s = FlayerMetrics.homeBackdropSaturation
        func one(_ c: Double) -> Double { min(max((y + s * (c - y)) * gain, 0), 1) }
        return (one(r), one(g), one(b))
    }

    /// The exposure the hero's sharp artwork gets: the same gain, but never brightening (a dark poster's artwork stays as it is).
    nonisolated static func artExposure(forGain gain: Double) -> Double { min(gain, 1) }

    /// A bitmap of the small copy with pixel access.
    private final class Bitmap {
        let context: CGContext
        let width: Int
        let height: Int
        init(context: CGContext, width: Int, height: Int) { self.context = context; self.width = width; self.height = height }

        var image: NSImage? { context.makeImage().map { NSImage(cgImage: $0, size: NSSize(width: width, height: height)) } }
        func makeImage() -> CGImage? { context.makeImage() }

        func forEachPixel(_ body: (Double, Double, Double) -> Void) {
            guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return }
            let stride = context.bytesPerRow
            for y in 0..<height {
                for x in 0..<width {
                    let p = data + y * stride + x * 4
                    let a = Double(p[3]) / 255
                    guard a > 0 else { continue }
                    body(Double(p[0]) / 255 / a, Double(p[1]) / 255 / a, Double(p[2]) / 255 / a)
                }
            }
        }

        func mapPixels(_ body: (Double, Double, Double) -> (Double, Double, Double)) {
            guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return }
            let stride = context.bytesPerRow
            for y in 0..<height {
                for x in 0..<width {
                    let p = data + y * stride + x * 4
                    let a = Double(p[3]) / 255
                    guard a > 0 else { continue }
                    let out = body(min(Double(p[0]) / 255 / a, 1), min(Double(p[1]) / 255 / a, 1), min(Double(p[2]) / 255 / a, 1))
                    p[0] = UInt8((out.0 * a * 255).rounded()); p[1] = UInt8((out.1 * a * 255).rounded()); p[2] = UInt8((out.2 * a * 255).rounded())
                }
            }
        }
    }

    private nonisolated static func draw(_ image: NSImage, pixels: Int) -> Bitmap? {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil), source.width > 0, source.height > 0 else { return nil }
        let width = max(pixels, 4)
        let height = max(Int((Double(width) * Double(source.height) / Double(source.width)).rounded()), 4)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        return Bitmap(context: context, width: width, height: height)
    }
}

/// Follows the poster of one title while the view is on screen and hands each picture to its content. The picture is already
/// decoded (off the main actor) when it arrives; a better one replaces the first with a cross-fade (none under Reduce Motion).
struct HomeArtLoader<Content: View>: View {
    let title: HomeTitle
    let home: FlayerHomeService
    @ViewBuilder let content: (HomeArt) -> Content

    @StateObject private var art: FlayerLocal<HomeArt>
    @Environment(\.flayerReduceMotion) private var reduceMotion

    init(title: HomeTitle, home: FlayerHomeService, @ViewBuilder content: @escaping (HomeArt) -> Content) {
        self.title = title
        self.home = home
        self.content = content
        // A poster that is already in memory is in the first frame: switching pages must not flash the wall.
        _art = StateObject(wrappedValue: FlayerLocal(HomeArt.start(for: title, posters: home.posters).art))
    }

    var body: some View {
        content(art.value)
            .task(id: title.key) {
                for await update in home.posters.updates(for: title, pixelWidth: FlayerMetrics.posterPixelWidth) {
                    if Task.isCancelled { break }
                    let next = HomeArt(image: update.image, source: update.source)
                    // The picture the first frame already shows arrives again from the stream: no change, no fade.
                    if art.value.image === update.image { art.value = next; continue }
                    withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { art.value = next }
                }
            }
    }
}

/// Follows the poster of the hero title. When the hero changes, the previous title's picture, ground and colour wash are cleared
/// at once (so that the old art is never under the new text), and each picture that arrives is graded off the main actor and then
/// published (the view publishes it with a cross-fade).
@MainActor
enum HomeHeroArtFollower {
    static func follow(hero: HomeTitle?, updates: (HomeTitle) -> AsyncStream<PosterUpdate>, art: FlayerLocal<HomeArt>,
                       cached: (HomeTitle) -> HomeArt? = { _ in nil },
                       prepare: (NSImage) async -> HomeBackdrop.Result? = { await HomeBackdrop.prepareOffMain($0) },
                       publish: (HomeArt) -> Void) async {
        // A hero whose poster and graded copy are both in memory is shown without a gap; otherwise the old art is cleared.
        art.value = hero.flatMap(cached) ?? HomeArt()
        guard let hero else { return }
        for await update in updates(hero) {
            if Task.isCancelled { break }
            // Grading reads every pixel of the small copy: done off the main actor, once per picture.
            let prepared = await prepare(update.image)
            if Task.isCancelled { break }
            publish(HomeArt(image: update.image, backdrop: prepared?.image, exposure: prepared?.gain ?? 1, source: update.source))
        }
    }
}
