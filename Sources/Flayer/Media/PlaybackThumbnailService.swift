import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import ImageIO

/// Independent decoding never seeks or reconfigures the playing engine.
public actor PlaybackThumbnailService {
    private struct Entry { let image: CGImage; var accessed: UInt64; let bytes: Int }
    private var cache: [String: Entry] = [:]
    private var clock: UInt64 = 0
    private var active: Task<CGImage?, Never>?
    private var activeKey: String?
    public let memoryLimit: Int
    public init(memoryLimit: Int = 64 * 1024 * 1024) { self.memoryLimit = max(1024 * 1024, memoryLimit) }

    public func thumbnail(url: URL, seconds: Double, maxPixelWidth: Int) async -> CGImage? {
        guard url.isFileURL, seconds.isFinite, seconds >= 0,
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        let width = min(1920, max(16, maxPixelWidth)), time = floor(seconds)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modified = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970.bitPattern ?? 0
        let inode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let key = "\(url.resolvingSymlinksInPath().standardizedFileURL.path)|\(attrs?[.size] ?? 0)|\(modified)|\(inode)|\(time)|\(width)"
        clock &+= 1
        if var hit = cache[key] { hit.accessed = clock; cache[key] = hit; return hit.image }
        if activeKey == key, let active { return await active.value }
        active?.cancel(); activeKey = key
        let task = Task<CGImage?, Never> {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: width, height: width)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
            do {
                return try await withTaskCancellationHandler(operation: {
                    try Task.checkCancellation()
                    let frame = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600))
                    try Task.checkCancellation(); return frame.image
                }, onCancel: { generator.cancelAllCGImageGeneration() })
            } catch {
                guard !Task.isCancelled else { return nil }
                return await Self.ffmpegImage(url: url, time: time, width: width)
            }
        }
        active = task
        let result = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        if activeKey == key { active = nil; activeKey = nil }
        guard !Task.isCancelled, !task.isCancelled, let result else { return nil }
        cache[key] = .init(image: result, accessed: clock, bytes: result.bytesPerRow * result.height)
        while cache.values.reduce(0, { $0 + $1.bytes }) > memoryLimit || cache.count > 128 {
            guard let oldest = cache.min(by: { $0.value.accessed < $1.value.accessed })?.key else { break }
            cache.removeValue(forKey: oldest)
        }
        return result
    }
    public func cancel() { active?.cancel(); active = nil; activeKey = nil }
    public func clear() { cancel(); cache.removeAll() }
    public var cachedImageCount: Int { cache.count }
    private static func ffmpegImage(url: URL, time: Double, width: Int) async -> CGImage? {
        guard let executable = BackendToolLocator.executable("ffmpeg") else { return nil }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerThumbnail-" + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let output = directory.appendingPathComponent("frame.png")
            let result = try await BackendProcess.run(executable: executable,
                arguments: ["-hide_banner", "-loglevel", "error", "-nostdin", "-ss", String(time), "-i", url.path,
                            "-map", "0:v:0", "-frames:v", "1", "-vf", "scale=min(\(width)\\,iw):-2", output.path], timeout: 15)
            try Task.checkCancellation()
            guard result.status == 0, let data = try? Data(contentsOf: output),
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        } catch { return nil }
    }
}
