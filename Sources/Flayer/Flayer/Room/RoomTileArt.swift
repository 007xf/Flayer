import AppKit
import CoreImage

/// The pictures of the wide tiles (recents, the drive, the sources, the live rooms): a still, a poster set in 16:9, up to three posters side by
/// side, the cover of a live room. They are read from files that are on this Mac already, made once off the main thread and kept in memory; a
/// tile only draws what it gets. Nothing here asks a library, a drive or a service for anything.
@MainActor
final class RoomTileArt {
    /// What a picture is made of. Small values only, so that a film played for another evening keeps its picture. A poster is written under
    /// a new file name every time and a still's file is named by where it came from; only a live cover is replaced under the same path.
    enum Key: Hashable, Sendable {
        case still(path: String, width: Int)
        /// A poster set in 16:9 on its own blur.
        case poster(path: String, width: Int)
        /// Up to three posters side by side.
        case collage(paths: [String], width: Int)
        case cover(path: String, modified: Date, width: Int)
    }

    /// The pixel widths to ask for (the height is always 9/16 of it).
    enum Width {
        /// Recents and the live rooms: a tile of 328 points at 2x.
        static let tile = 656
        static let source = 960
    }

    static let shared = RoomTileArt()

    /// Pictures being made at once.
    static let atOnce = 4

    private struct Entry { let image: NSImage; let cost: Int; var tick: Int }
    private struct CoverPlace: Hashable { let path: String; let width: Int }
    @MainActor private final class Job {
        var task: Task<NSImage?, Never>?
        var waiting = Set<Int>()
    }

    private let byteLimit: Int
    private let make: @Sendable (Key) -> CGImage?
    private var entries: [Key: Entry] = [:]
    private(set) var totalBytes = 0
    private var tick = 0
    /// The newest cover made for a path: what the live page draws before it knows the files' dates.
    private var covers: [CoverPlace: Date] = [:]
    private var jobs: [Key: Job] = [:]
    private var running = 0
    private var queue: [CheckedContinuation<Void, Never>] = []
    private var lastTicket = 0
    /// Raised by `removeAll`: what was being made then is not kept.
    private var epoch = 0

    /// `make`: stands in for the files in a test.
    init(byteLimit: Int = 64 << 20, make: @escaping @Sendable (Key) -> CGImage? = { RoomTileArt.make($0) }) {
        self.byteLimit = max(byteLimit, 1)
        self.make = make
    }

    // MARK: Asking

    /// From memory only: the first frame of a tile.
    func cached(_ key: Key) -> NSImage? {
        guard let entry = entries[key] else { return nil }
        tick += 1
        entries[key]?.tick = tick
        return entry.image
    }

    /// The newest cover in memory, whatever the file's date is by now: the first frame of the live page.
    func latestCover(path: String, width: Int) -> NSImage? {
        covers[CoverPlace(path: path, width: width)].flatMap { cached(.cover(path: path, modified: $0, width: width)) }
    }

    /// The picture, made off the main thread when it is not in memory; nil when a file cannot be read (it is tried again the next time) or
    /// the caller was cancelled. Two tiles that want the same picture share the work; it is given up when nobody waits for it any more.
    func image(_ key: Key) async -> NSImage? {
        if let known = cached(key) { return known }
        let job = jobs[key] ?? begin(key)
        lastTicket += 1
        let ticket = lastTicket
        job.waiting.insert(ticket)
        let image = await withTaskCancellationHandler { await job.task?.value } onCancel: {
            Task { @MainActor in self.leave(job, ticket, key) }
        }
        job.waiting.remove(ticket)
        return Task.isCancelled ? nil : image
    }

    /// The history was cleared: nothing stays, and what is being made is dropped.
    func removeAll() {
        epoch += 1
        for job in jobs.values { job.task?.cancel() }
        jobs = [:]; entries = [:]; covers = [:]
        totalBytes = 0
    }

    /// The rooms with these pictures have left the history, or the files are gone: when such a room is watched again, its picture is written under
    /// the same path, and the old one must not stand there until it is made. What is being made of them is dropped too.
    func forgetCovers(of paths: Set<String>) {
        guard !paths.isEmpty else { return }
        func isOne(_ key: Key) -> Bool {
            if case .cover(let path, _, _) = key { return paths.contains(path) }
            return false
        }
        for (key, job) in jobs where isOne(key) { job.task?.cancel(); jobs[key] = nil }
        for key in entries.keys.filter(isOne) { drop(key) }
        covers = covers.filter { !paths.contains($0.key.path) }
    }

    private func leave(_ job: Job, _ ticket: Int, _ key: Key) {
        job.waiting.remove(ticket)
        guard job.waiting.isEmpty, jobs[key] === job else { return }
        job.task?.cancel()
        jobs[key] = nil
    }

    private func begin(_ key: Key) -> Job {
        let job = Job(), asked = epoch, make = make
        jobs[key] = job
        job.task = Task { @MainActor in
            await self.enter()
            defer { self.exit() }
            guard !Task.isCancelled else { return nil }
            let made = await Task.detached(priority: .userInitiated) { make(key) }.value
            if self.jobs[key] === job { self.jobs[key] = nil }
            guard !Task.isCancelled, self.epoch == asked else { return nil }
            guard let made else { self.coverFailed(key); return nil }
            let image = NSImage(cgImage: made, size: NSSize(width: made.width, height: made.height))
            self.keep(image, cost: made.bytesPerRow * made.height, key)
            return image
        }
        return job
    }

    private func enter() async {
        if running < Self.atOnce { running += 1; return }
        await withCheckedContinuation { queue.append($0) }
    }

    /// The place goes to the next in the queue, or is free.
    private func exit() {
        if queue.isEmpty { running -= 1 } else { queue.removeFirst().resume() }
    }

    private func keep(_ image: NSImage, cost: Int, _ key: Key) {
        if case .cover(let path, let modified, let width) = key {
            let place = CoverPlace(path: path, width: width)
            // The file of the older date is gone: its picture is of no use any more.
            if let known = covers[place], known != modified {
                guard known < modified else { return }
                drop(.cover(path: path, modified: known, width: width))
            }
            covers[place] = modified
        }
        guard cost <= byteLimit else { return }
        drop(key)
        tick += 1
        entries[key] = Entry(image: image, cost: cost, tick: tick)
        totalBytes += cost
        while totalBytes > byteLimit, let oldest = entries.min(by: { $0.value.tick < $1.value.tick }) { drop(oldest.key) }
    }

    /// The file that took the place of a cover cannot be read: the picture made of the one before is not the room's any more.
    private func coverFailed(_ key: Key) {
        guard case .cover(let path, let modified, let width) = key else { return }
        let place = CoverPlace(path: path, width: width)
        guard let known = covers[place], known <= modified else { return }
        drop(.cover(path: path, modified: known, width: width))
        covers[place] = nil
    }

    private func drop(_ key: Key) {
        if let old = entries.removeValue(forKey: key) { totalBytes -= old.cost }
    }

    // MARK: What counts as a picture

    /// Whether a stored poster shows the film. A remembered failure, a row that waits to be matched again and a poster drawn with nothing but the
    /// title do not; a drawn one that holds a frame of the film does. The caller still has to look whether its file exists.
    nonisolated static func isPicture(_ record: ArtworkRecord) -> Bool {
        record.source != .miss && !record.isPendingRescope && !record.fileName.isEmpty && !ArtworkFrameAttempt.isTitleOnly(record)
    }

    // MARK: Making

    /// The gap between two posters of a collage: 2 points on a tile at 2x, about 1 where a list draws the same picture small.
    nonisolated static let collageGap: CGFloat = 4

    /// What a poster set in 16:9 takes of the width, at the right edge.
    nonisolated static let posterShare: CGFloat = 2.0 / 3 * 9 / 16

    nonisolated static func size(width: Int) -> CGSize { CGSize(width: width, height: Int((Double(width) * 9 / 16).rounded())) }

    nonisolated static func make(_ key: Key) -> CGImage? {
        switch key {
        case .still(let path, let width):
            guard let picture = decode(path, filling: size(width: width)) else { return nil }
            return picture.cropping(to: middle(of: picture))
        case .cover(let path, _, let width):
            guard !isCutOff(path), let picture = decode(path, filling: size(width: width)) else { return nil }
            return picture.cropping(to: crop(cover: picture))
        case .poster(let path, let width):
            // Sharp it is only as wide as the tile is high, times 2/3.
            guard let poster = PosterDecoder.decode(fileAt: URL(fileURLWithPath: path), pixelWidth: width / 2) else { return nil }
            return compose(poster: poster.image, size: size(width: width))
        case .collage(let paths, let width):
            let strip = Int((Double(width) / Double(min(max(paths.count, 1), 3)) * 1.2).rounded(.up))
            return compose(posters: paths.prefix(3).compactMap { PosterDecoder.decode(fileAt: URL(fileURLWithPath: $0), pixelWidth: strip)?.image },
                           size: size(width: width), gap: collageGap)
        }
    }

    /// A JPEG that ends too early is decoded all the same, grey from there on, and nothing says so. Its end mark is what tells; a few bytes may follow it.
    private nonisolated static func isCutOff(_ path: String) -> Bool {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), data.starts(with: [0xFF, 0xD8]) else { return false }
        return data.suffix(64).range(of: Data([0xFF, 0xD9])) == nil
    }

    /// As small as still fills `size`; never enlarged.
    private nonisolated static func decode(_ path: String, filling size: CGSize) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (facts[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (facts[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, width > 0, height > 0 else { return nil }
        let scale = min(max(size.width / width, size.height / height), 1)
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(Int((max(width, height) * scale).rounded(.up)), 1),
        ] as CFDictionary)
    }

    /// The part of a live cover a 16:9 tile shows, from the upper left. A wide one loses the same at both sides; of a tall one (a room in
    /// portrait) little goes at the top, where the face is, and the most at the bottom.
    nonisolated static func crop(cover: CGImage) -> CGRect { part(of: cover, lostAbove: 0.15) }

    private nonisolated static func middle(of picture: CGImage) -> CGRect { part(of: picture, lostAbove: 0.5) }

    private nonisolated static func part(of picture: CGImage, lostAbove share: CGFloat) -> CGRect {
        let width = CGFloat(picture.width), height = CGFloat(picture.height)
        if width * 9 > height * 16 {
            let kept = max((height * 16 / 9).rounded(), 1)
            return CGRect(x: ((width - kept) / 2).rounded(), y: 0, width: kept, height: height)
        }
        let kept = min(max((width * 9 / 16).rounded(), 1), height)
        return CGRect(x: 0, y: ((height - kept) * share).rounded(), width: width, height: kept)
    }

    // MARK: Composing

    private nonisolated static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    /// Thread-safe and expensive to make.
    private nonisolated static let context = CIContext(options: [.workingColorSpace: space, .outputColorSpace: space, .cacheIntermediates: false])

    private nonisolated static func canvas(_ size: CGSize) -> CGContext? {
        let made = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        made?.interpolationQuality = .high
        return made
    }

    /// Up to three posters as upright strips in the order given, a transparent gap between them. Each fills its strip: cut the same at both
    /// sides, and where it loses height, less at the top, so that the faces stay. One poster alone is set on its own blur.
    nonisolated static func compose(posters: [CGImage], size: CGSize, gap: CGFloat) -> CGImage? {
        let shown = Array(posters.prefix(3))
        guard shown.count > 1 else { return shown.first.flatMap { compose(poster: $0, size: size) } }
        guard let canvas = canvas(size) else { return nil }
        let count = CGFloat(shown.count), share = (size.width - gap * (count - 1)) / count
        for (index, poster) in shown.enumerated() {
            // Whole pixels, and the last strip ends at the edge.
            let left = (CGFloat(index) * (share + gap)).rounded(), right = index == shown.count - 1 ? size.width : (CGFloat(index) * (share + gap) + share).rounded()
            draw(poster, in: CGRect(x: left, y: 0, width: right - left, height: size.height), lostAbove: 0.30, on: canvas)
        }
        return canvas.makeImage()
    }

    /// Fills `frame` (from the lower left, as the canvas counts) with the picture.
    private nonisolated static func draw(_ picture: CGImage, in frame: CGRect, lostAbove: CGFloat, on canvas: CGContext) {
        let width = CGFloat(picture.width), height = CGFloat(picture.height), scale = max(frame.width / width, frame.height / height)
        let drawn = CGSize(width: width * scale, height: height * scale)
        canvas.saveGState()
        canvas.clip(to: frame)
        canvas.draw(picture, in: CGRect(x: frame.midX - drawn.width / 2, y: frame.maxY + (drawn.height - frame.height) * lostAbove - drawn.height, width: drawn.width, height: drawn.height))
        canvas.restoreGState()
    }

    /// How a poster is set in 16:9, chosen by eye on tiles of 188 to 440 points.
    enum PosterSetting {
        /// This much of the poster, from its left edge on, is carried on to the left: there is mostly ground there, and seldom the figure.
        static let carried: CGFloat = 0.26
        /// Out of focus up and down (a share of the tile's height); along the tile it is as much more as that part is stretched.
        static let blur: CGFloat = 0.075
        /// The light that is left at the far left, and how far from the poster it has fallen to that (a share of the tile's width).
        static let light: CGFloat = 0.62
        static let fall: CGFloat = 0.42
        /// The poster comes out of that ground across this share of the tile's width.
        static let melt: CGFloat = 0.10
    }

    /// A poster file of this shape or wider fills the tile.
    nonisolated static let wideFrom: CGFloat = 1.2

    /// The whole poster at the right edge, as high as the tile. The rest is the ground of the same poster: the part at its left edge, turned over at that
    /// edge, enlarged, out of focus and darker the further away, so that every colour goes on where the poster begins and no second figure
    /// stands beside the first. A picture that is wide itself simply fills the tile.
    nonisolated static func compose(poster: CGImage, size: CGSize) -> CGImage? {
        let all = CGRect(origin: .zero, size: size), aspect = CGFloat(poster.width) / CGFloat(max(poster.height, 1))
        if aspect >= wideFrom {
            guard let canvas = canvas(size) else { return nil }
            draw(poster, in: all, lostAbove: 0.5, on: canvas)
            return canvas.makeImage()
        }
        let source = CIImage(cgImage: poster), e = source.extent, scale = size.height / e.height, width = e.width * scale, edge = size.width - width
        let placed = source.clampedToExtent().transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let sharp = placed.transformed(by: CGAffineTransform(translationX: edge, y: 0)).cropped(to: CGRect(x: edge, y: 0, width: width, height: size.height))
        // Blurred at the poster's own size and stretched afterwards. Its edge lies at 0 there, and stays where the poster begins.
        let stretch = max(edge / (width * PosterSetting.carried), 1)
        let blurred = placed.applyingGaussianBlur(sigma: size.height * PosterSetting.blur)
            .cropped(to: CGRect(x: -width, y: 0, width: width * 2, height: size.height))
        let left = blurred.transformed(by: CGAffineTransform(scaleX: -stretch, y: 1)).transformed(by: CGAffineTransform(translationX: edge, y: 0))
        func ramp(_ from: CGFloat, _ to: CGFloat, _ first: CGFloat, _ last: CGFloat) -> CIImage? {
            CIFilter(name: "CISmoothLinearGradient", parameters: [
                "inputPoint0": CIVector(x: from, y: 0), "inputPoint1": CIVector(x: to, y: 0),
                "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: first), "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: last),
            ])?.outputImage?.cropped(to: all)
        }
        guard let shade = ramp(edge - size.width * PosterSetting.fall, edge, 1 - PosterSetting.light, 0),
              let melt = ramp(edge, edge + size.width * PosterSetting.melt, 0, 1) else { return nil }
        let field = shade.composited(over: left.cropped(to: all))
        let whole = sharp.applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: field, kCIInputMaskImageKey: melt]).cropped(to: all)
        return context.createCGImage(whole, from: all, format: .RGBA8, colorSpace: space)
    }
}
