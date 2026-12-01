import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import Darwin
import ImageIO

/// Independent decoding never seeks or reconfigures the playing engine.
public actor PlaybackThumbnailService {
    private struct Entry { let image: CGImage; var accessed: UInt64; let bytes: Int }
    private struct Request {
        let generation: UInt64
        let task: Task<CGImage?, Never>
    }
    typealias ImageGenerator = @Sendable (URL, Double, Int) async -> CGImage?

    private var cache: [String: Entry] = [:]
    private var clock: UInt64 = 0
    private var active: [UUID: Request] = [:]
    private var minimumGeneration: UInt64 = 0
    private let generate: ImageGenerator
    public let memoryLimit: Int

    public init(memoryLimit: Int = 64 * 1024 * 1024) {
        self.init(memoryLimit: memoryLimit, generate: Self.generateImage)
    }

    init(memoryLimit: Int = 64 * 1024 * 1024, generate: @escaping ImageGenerator) {
        self.memoryLimit = max(1024 * 1024, memoryLimit)
        self.generate = generate
    }

    public func thumbnail(url: URL, seconds: Double, maxPixelWidth: Int) async -> CGImage? {
        await thumbnail(url: url, seconds: seconds, maxPixelWidth: maxPixelWidth, generation: minimumGeneration)
    }

    func thumbnail(url: URL, seconds: Double, maxPixelWidth: Int, generation: UInt64) async -> CGImage? {
        guard generation >= minimumGeneration, !Task.isCancelled,
              url.isFileURL, seconds.isFinite, seconds >= 0,
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        let width = min(1920, max(16, maxPixelWidth)), time = floor(seconds)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modified = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970.bitPattern ?? 0
        let inode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let key = "\(url.resolvingSymlinksInPath().standardizedFileURL.path)|\(attrs?[.size] ?? 0)|\(modified)|\(inode)|\(time)|\(width)"
        clock &+= 1
        if var hit = cache[key] { hit.accessed = clock; cache[key] = hit; return hit.image }

        // Each caller owns its request, even when two callers miss the same cache key.
        let id = UUID()
        let task = Task { await generate(url, time, width) }
        active[id] = Request(generation: generation, task: task)
        let result = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        active.removeValue(forKey: id)
        guard !Task.isCancelled, !task.isCancelled, let result else { return nil }
        store(result, key: key)
        return result
    }

    /// A picture of a network item read through a cache-only loopback address of the byte cache. The cache
    /// key is the file version's cache identity (never the per-registration address), so two items never share
    /// a picture; the generation cutoff drops requests of an item that is no longer current.
    func thumbnail(cachedRemote url: URL, identity: String, seconds: Double, maxPixelWidth: Int, generation: UInt64) async -> CGImage? {
        guard generation >= minimumGeneration, !Task.isCancelled, !url.isFileURL, !identity.isEmpty,
              seconds.isFinite, seconds >= 0 else { return nil }
        let width = min(1920, max(16, maxPixelWidth)), time = floor(seconds)
        let key = "remote|\(identity)|\(time)|\(width)"
        clock &+= 1
        if var hit = cache[key] { hit.accessed = clock; cache[key] = hit; return hit.image }
        let id = UUID()
        let task = Task { await generate(url, time, width) }
        active[id] = Request(generation: generation, task: task)
        let result = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        active.removeValue(forKey: id)
        guard generation >= minimumGeneration, !Task.isCancelled, !task.isCancelled, let result else { return nil }
        store(result, key: key)
        return result
    }

    private func store(_ image: CGImage, key: String) {
        cache[key] = .init(image: image, accessed: clock, bytes: image.bytesPerRow * image.height)
        while cache.values.reduce(0, { $0 + $1.bytes }) > memoryLimit || cache.count > 128 {
            guard let oldest = cache.min(by: { $0.value.accessed < $1.value.accessed })?.key else { break }
            cache.removeValue(forKey: oldest)
        }
    }

    /// The cutoff also rejects requests for an old item that reach this actor after the switch.
    func cancelRequests(olderThan generation: UInt64) {
        minimumGeneration = max(minimumGeneration, generation)
        for request in active.values where request.generation < minimumGeneration { request.task.cancel() }
    }

    public func cancel() {
        for request in active.values { request.task.cancel() }
        active.removeAll()
    }

    public func clear() { cancel(); cache.removeAll() }

    /// Drops cached hover pictures of network videos (either one file version or all of them, e.g. when the byte cache is cleared).
    func clearRemote(identity: String? = nil) {
        let prefix = identity.map { "remote|\($0)|" } ?? "remote|"
        cache = cache.filter { !$0.key.hasPrefix(prefix) }
    }

    public var cachedImageCount: Int { cache.count }

    private static func generateImage(url: URL, time: Double, width: Int) async -> CGImage? {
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
            return await ffmpegImage(url: url, time: time, width: width)
        }
    }

    static func ffmpegImage(
        url: URL, time: Double, width: Int,
        run: @Sendable ([String], [String: String]?) async throws -> Int32 = PlaybackThumbnailService.runFFmpeg
    ) async -> CGImage? {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerThumbnail-" + UUID().uuidString)
        do {
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let output = directory.appendingPathComponent("frame.png")
            var arguments = ["-hide_banner", "-loglevel", url.isFileURL ? "error" : "quiet", "-nostdin"]
            var environment: [String: String]?
            let input: URL
            if url.isFileURL {
                input = url
            } else {
                guard url.scheme == "http", url.host == "127.0.0.1" else { return nil }
                input = directory.appendingPathComponent("input.ffconcat")
                try writeRemoteInput(url: url, time: time, to: input)
                arguments += ["-f", "concat", "-safe", "0", "-protocol_whitelist", "file,http,tcp"]
                environment = ProcessInfo.processInfo.environment.filter {
                    !["http_proxy", "https_proxy", "all_proxy", "ffreport"].contains($0.key.lowercased())
                }
            }
            arguments += ["-ss", String(time), "-i", input.path,
                          "-map", "0:v:0", "-frames:v", "1", "-vf", "scale=min(\(width)\\,iw):-2", output.path]
            let status = try await run(arguments, environment)
            try Task.checkCancellation()
            guard status == 0, let data = try? Data(contentsOf: output),
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        } catch { return nil }
    }

    private static func runFFmpeg(_ arguments: [String], _ environment: [String: String]?) async throws -> Int32 {
        guard let executable = BackendToolLocator.executable("ffmpeg") else { throw BackendProcess.Failure.missingExecutable }
        return try await BackendProcess.run(executable: executable, arguments: arguments, timeout: 15,
                                             killProcessGroup: true, environment: environment).status
    }

    private static func writeRemoteInput(url: URL, time: Double, to manifest: URL) throws {
        let quotedURL = url.absoluteString.replacingOccurrences(of: "'", with: "'\\''")
        // A duration enables input-side seeking in concat. This is the only segment, so the hint
        // just has to include the requested time. The demuxer still reads to the actual EOF.
        let content = "ffconcat version 1.0\nfile '\(quotedURL)'\noption protocol_whitelist http,tcp\nduration \(time + 1)\n"
        let descriptor = manifest.path.withCString {
            Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        guard Darwin.fchmod(descriptor, mode_t(0o600)) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try handle.write(contentsOf: Data(content.utf8))
    }
}
