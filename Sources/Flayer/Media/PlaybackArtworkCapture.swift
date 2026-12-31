import AVFoundation
import CoreImage

/// The first usable decoded picture around the initial start or resume position.
/// Playback updates drive bounded opportunities to capture; there is no seek,
/// additional media reader, or scheduled retry in this path.
@MainActor
final class PlaybackArtworkCapture {
    nonisolated static let maximumEdge = 480

    struct Window {
        let minimumPosition: Double
        private let end: Double
        private var remaining = 5
        private var next: Double

        init(start: Double) {
            minimumPosition = max(0, start - 0.25)
            end = start + 12
            next = minimumPosition
        }

        mutating func claim(at position: Double) -> Bool {
            guard remaining > 0, position >= next, position <= end else { return false }
            remaining -= 1
            next = position + 1
            return true
        }

        func isFinished(at position: Double) -> Bool { remaining == 0 || position > end }
    }

    private struct Request {
        let url: URL
        let storeGeneration: Int
        let keepWholeFrame: Bool
        var window: Window
    }

    private var request: Request?
    private(set) var task: Task<Void, Never>?
    private var output: AVPlayerItemVideoOutput?
    private weak var item: AVPlayerItem?
    private lazy var context = CIContext(options: [.cacheIntermediates: false])

    func begin(url: URL, storeGeneration: Int, start: Double, keepWholeFrame: Bool = false) {
        reset()
        request = Request(url: url, storeGeneration: storeGeneration, keepWholeFrame: keepWholeFrame, window: Window(start: start))
    }

    func reset() {
        task?.cancel()
        task = nil
        request = nil
        if let output { item?.remove(output) }
        output = nil
        item = nil
    }

    @discardableResult
    func observe(position: Double, playerItem: AVPlayerItem?, samplingEnabled: Bool = true,
                 readMPV: @escaping @MainActor (Double) async -> RGBFrame?,
                 offer: @escaping @MainActor (URL, RGBFrame, Int) -> Void,
                 onExhausted: @escaping @MainActor () -> Void = {}) -> Task<Void, Never>? {
        guard task == nil, var request else { return nil }
        if request.window.isFinished(at: position) { reset(); onExhausted(); return nil }
        guard samplingEnabled else { return nil }
        // Give the player output a chance to start delivering video before the first
        // capture opportunity. Rebind if a quality switch replaced the player item.
        if let playerItem, item !== playerItem {
            if let output { item?.remove(output) }
            let replacement = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            playerItem.add(replacement)
            item = playerItem
            output = replacement
            return nil
        }
        guard request.window.claim(at: position) else { return nil }
        self.request = request
        task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let frame: RGBFrame?
            if let playerItem { frame = self.systemFrame(from: playerItem, minimumPosition: request.window.minimumPosition) }
            else { frame = await readMPV(request.window.minimumPosition) }
            guard !Task.isCancelled else { return }
            let picture = await Task.detached(priority: .utility) {
                frame.flatMap { frame -> RGBFrame? in
                    let cropped = frame.croppingBlackBars()
                    return PosterFrameScorer.score(cropped).isAcceptable ? (request.keepWholeFrame ? frame : cropped) : nil
                }
            }.value
            guard !Task.isCancelled else { return }
            self.task = nil
            if let picture {
                self.reset()
                offer(request.url, picture, request.storeGeneration)
            } else if request.window.isFinished(at: position) {
                self.reset()
                onExhausted()
            }
        }
        return task
    }

    private func systemFrame(from item: AVPlayerItem, minimumPosition: Double) -> RGBFrame? {
        guard self.item === item, let output else { return nil }
        let time = item.currentTime()
        var displayed = CMTime.invalid
        guard time.seconds >= minimumPosition,
              let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &displayed),
              displayed.seconds + 0.25 >= minimumPosition else { return nil }
        return rgbFrame(buffer)
    }

    /// Only during the existing capture window, borrow the displayed buffer before teardown.
    /// After acceptance/expiry there is no attached output; never attach another for leaving.
    func bufferedLeavingFrame(for playerItem: AVPlayerItem?) -> (@MainActor () -> RGBFrame?)? {
        guard let playerItem, item === playerItem, let output,
              let buffer = output.copyPixelBuffer(forItemTime: playerItem.currentTime(), itemTimeForDisplay: nil) else { return nil }
        return { [weak self] in self?.rgbFrame(buffer) }
    }

    private func rgbFrame(_ buffer: CVPixelBuffer) -> RGBFrame? {
        let image = CIImage(cvPixelBuffer: buffer)
        let extent = image.extent
        let scale = min(1, CGFloat(Self.maximumEdge) / max(extent.width, extent.height))
        let scaled = image.transformed(by: .init(scaleX: scale, y: scale))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let resized = context.createCGImage(scaled, from: scaled.extent.integral, format: .RGBA8, colorSpace: colorSpace),
              let bitmap = CGContext(data: nil, width: resized.width, height: resized.height, bitsPerComponent: 8,
                                     bytesPerRow: resized.width * 4, space: colorSpace,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = bitmap.data else { return nil }
        bitmap.draw(resized, in: CGRect(x: 0, y: 0, width: resized.width, height: resized.height))
        let rgba = data.bindMemory(to: UInt8.self, capacity: resized.width * resized.height * 4)
        var pixels = [UInt8]()
        pixels.reserveCapacity(resized.width * resized.height * 3)
        for offset in stride(from: 0, to: resized.width * resized.height * 4, by: 4) {
            pixels.append(rgba[offset])
            pixels.append(rgba[offset + 1])
            pixels.append(rgba[offset + 2])
        }
        return RGBFrame(width: resized.width, height: resized.height, pixels: pixels)
    }
}
