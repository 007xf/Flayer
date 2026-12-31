import AppKit
import AVFoundation
import CryptoKit

/// Poster frames for local files that are NOT the current media (continue watching,
/// playlist rows). Uses the bundled FFmpeg when present (any container), otherwise
/// AVFoundation. Results are cached in memory and, when history is enabled, on disk.
/// At most two extractions run at once and the disk cache is trimmed oldest first.
@MainActor
final class FlayerThumbnailCache {
    static let shared = FlayerThumbnailCache(
        directory: FlayerUITestEnvironment.rootURL?.appendingPathComponent("05 面板缓存/Thumbnails", isDirectory: true),  // l10n-ignore
        persistsThumbnails: { FlayerPreferencesStore.shared.value.persistHistory })
    nonisolated static let maximumConcurrentExtractions = 2
    nonisolated static let diskLimitBytes = 200 * 1024 * 1024
    /// Trim after this many newly written thumbnails (and once at launch).
    nonisolated static let pruneInterval = 25
    nonisolated private static let diskQueue = DispatchQueue(label: "flayer.thumbnail-disk", qos: .utility)

    private let memory = NSCache<NSString, NSImage>()
    private var inflight: [String: Task<NSImage?, Never>] = [:]
    private var generation = UUID()
    /// Callers still waiting for each in-flight thumbnail. When the last one is cancelled
    /// (a row scrolled away, the 简索 selection moved on) the extraction is cancelled too,
    /// so it does not hold a slot ahead of the thumbnails actually on screen.
    private var waiting: [String: Set<UUID>] = [:]
    private let gate = ThumbnailExtractionGate(limit: FlayerThumbnailCache.maximumConcurrentExtractions)
    private let directory: URL
    private let persistsThumbnails: @MainActor () -> Bool
    private let extractFrame: @Sendable (URL, Double, Int, Bool) async -> Frame?
    // Tests can hold submitted disk work until the history switch starts the drain.
    var submitDiskAccessForTesting: (@MainActor (DispatchQueue, @escaping @Sendable () -> Void) -> Void)?
    static var willDrainDiskForTesting: (@MainActor () -> Void)?

    struct Frame: Sendable {
        let image: NSImage
        var jpeg: Data? = nil
    }

    init(directory: URL? = nil, persistsThumbnails: @escaping @MainActor () -> Bool = { true },
         extractFrame: (@Sendable (URL, Double, Int) async -> Frame?)? = nil) {
        self.directory = directory ?? FlayerStorageLocations.caches.appendingPathComponent("Thumbnails", isDirectory: true)
        self.persistsThumbnails = persistsThumbnails
        if let extractFrame {
            self.extractFrame = { url, time, width, _ in await extractFrame(url, time, width) }
        } else {
            self.extractFrame = { await Self.extract(url: $0, at: $1, width: $2, still: $3) }
        }
        memory.countLimit = 300
        memory.totalCostLimit = 64 * 1024 * 1024
        let folder = self.directory
        if persistsThumbnails() {
            Self.diskQueue.async { Self.prune(directory: folder, limit: Self.diskLimitBytes) }
        }
    }

    /// Called before history is switched off. Later submissions see the disabled preference on the main actor.
    static func finishPendingDiskAccess() {
        willDrainDiskForTesting?()
        diskQueue.sync {}
    }

    func clear() {
        generation = UUID()
        memory.removeAllObjects()
        inflight.values.forEach { $0.cancel() }
        inflight.removeAll()
        waiting.removeAll()
        Self.diskQueue.sync { try? FileManager.default.removeItem(at: directory) }
    }

    /// Puts a ready-made image where `image(for:at:width:)` will find it (offscreen snapshots use generated posters).
    func seed(_ image: NSImage, for url: URL, at seconds: Double?, width: Int) {
        memory.setObject(image, forKey: Self.cacheKey(url, seconds: seconds, width: width) as NSString, cost: Self.imageMemoryCost(image))
    }

    private nonisolated static func imageMemoryCost(_ image: NSImage) -> Int {
        if let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return rep.pixelsWide * rep.pixelsHigh * 4
        }
        let width = max(1, Int(image.size.width.rounded()))
        let height = max(1, Int(image.size.height.rounded()))
        return width * height * 4
    }

    /// Poster for `url` near `seconds` (defaults to 10% into short files / 60 s otherwise).
    func image(for url: URL, at seconds: Double? = nil, width: Int = 320) async -> NSImage? {
        guard url.isFileURL else { return nil }
        let requestedGeneration = generation
        let key = await Task.detached(priority: .utility) { () -> String? in
            guard FileManager.default.isReadableFile(atPath: url.path) else { return nil }
            return Self.cacheKey(url, seconds: seconds, width: width)
        }.value
        guard let key, generation == requestedGeneration else { return nil }
        if let hit = memory.object(forKey: key as NSString) { return hit }
        guard !Task.isCancelled else { return nil }
        let task: Task<NSImage?, Never>
        if let running = inflight[key] {
            task = running
        } else {
            let directory = self.directory, gate = self.gate, extract = self.extractFrame
            let requestedPersistence = persistsThumbnails()
            task = Task.detached(priority: .utility) { [weak self] in
                let output = directory.appendingPathComponent(key + ".jpg")
                if requestedPersistence, let cached = await self?.readCachedFrame(at: output, generation: requestedGeneration) {
                    return cached
                }
                guard await gate.acquire() else { return nil }   // cancelled while queued
                let frame = Task.isCancelled ? nil : await extract(url, seconds ?? 60, width, false)
                var wrote = false
                if let jpeg = frame?.jpeg, requestedPersistence, let self {
                    wrote = await self.accessDisk(generation: requestedGeneration, fallback: false) {
                        do {
                            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                            try jpeg.write(to: output, options: .atomic)
                            return true
                        } catch { return false }  // The image remains available in memory.
                    }
                }
                let shouldPrune = await gate.release(wrote: wrote)
                if shouldPrune, let self {
                    await self.accessDisk(generation: requestedGeneration, fallback: ()) {
                        Self.prune(directory: directory, limit: Self.diskLimitBytes)
                    }
                }
                return Task.isCancelled ? nil : frame?.image
            }
            inflight[key] = task
        }
        let token = UUID()
        waiting[key, default: []].insert(token)
        let image = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.stopWaiting(key, token: token, task: task) }
        }
        guard generation == requestedGeneration else { return nil }
        waiting[key]?.remove(token)
        if waiting[key]?.isEmpty == true { waiting[key] = nil }
        if inflight[key] == task { inflight[key] = nil }
        if let image, !task.isCancelled { memory.setObject(image, forKey: key as NSString, cost: Self.imageMemoryCost(image)) }
        return Task.isCancelled || task.isCancelled ? nil : image
    }

    enum StillFrameResult: Sendable {
        case found(image: NSImage, file: URL?)
        case absent
        case unavailable
    }

    func stillFrame(for url: URL, videoWidth: Int?) async -> (image: NSImage, file: URL?)? {
        if case .found(let image, let file) = await stillFrameResult(for: url, videoWidth: videoWidth) {
            return (image, file)
        }
        return nil
    }

    /// Large landscape fallback. The subscriber's still cache owns these pixels, not the row-thumbnail
    /// memory/disk tier. No extractions in passive or snapshot sessions. Readability can itself block
    /// on a mounted share; it shares the side-car's two actual thread slots for that volume.
    func stillFrameResult(for url: URL, videoWidth: Int?, isPassive: Bool = false, duration: Double? = nil) async -> StillFrameResult {
        guard url.isFileURL, !isPassive, !FlayerSnapshotMode.isActive else { return .absent }
        guard !Task.isCancelled else { return .unavailable }
        let width = videoWidth.flatMap { $0 > 0 ? min($0, 1920) : nil } ?? 1280
        // A third into a short clip: its very start is often black.
        let time = duration.flatMap { $0.isFinite && $0 > 0 ? min(60, $0 / 3) : nil } ?? 60
        let requestedGeneration = generation, gate = self.gate, extract = self.extractFrame
        guard await StillLocalIOPool.shared.read(at: url, { FileManager.default.isReadableFile(atPath: url.path) }) == true,
              !Task.isCancelled, requestedGeneration == generation, !FlayerSnapshotMode.isActive else { return .unavailable }
        let task = Task.detached(priority: .utility) { () -> NSImage? in
            guard !Task.isCancelled, await gate.acquire() else { return nil }
            let frame = Task.isCancelled ? nil : await extract(url, time, width, true)
            _ = await gate.release()
            return Task.isCancelled ? nil : frame?.image
        }
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled, requestedGeneration == generation, !FlayerSnapshotMode.isActive,
              let result else { return .unavailable }
        return .found(image: result, file: nil)
    }

    private func readCachedFrame(at output: URL, generation: UUID) async -> NSImage? {
        let image: NSImage? = await accessDisk(generation: generation, fallback: nil) {
            guard let image = NSImage(contentsOf: output) else { return nil }
            // Recently used thumbnails survive trimming.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: output.path)
            return image
        }
        guard !Task.isCancelled, generation == self.generation, persistsThumbnails() else { return nil }
        return image
    }

    private func accessDisk<Result: Sendable>(generation: UUID, fallback: Result,
                                               _ operation: @escaping @Sendable () -> Result) async -> Result {
        await withCheckedContinuation { continuation in
            guard !Task.isCancelled, generation == self.generation, persistsThumbnails() else {
                continuation.resume(returning: fallback)
                return
            }
            // Validation and submission are ordered with clear and the history switch on the main actor.
            let work: @Sendable () -> Void = { continuation.resume(returning: operation()) }
            if let submitDiskAccessForTesting {
                submitDiskAccessForTesting(Self.diskQueue, work)
            } else {
                Self.diskQueue.async(execute: work)
            }
        }
    }

    private func stopWaiting(_ key: String, token: UUID, task: Task<NSImage?, Never>) {
        waiting[key]?.remove(token)
        guard waiting[key]?.isEmpty ?? true, inflight[key] == task else { return }
        task.cancel()
        inflight[key] = nil
        waiting[key] = nil
    }

    /// For tests: extractions still queued or running.
    var inflightCount: Int { inflight.count }

    nonisolated private static func extract(url: URL, at time: Double, width: Int, still: Bool) async -> Frame? {
        if let ffmpeg = BackendToolLocator.executable("ffmpeg") {
            let runner = LiveProcessRunner(maximumOutputBytes: 4 * 1024 * 1024)
            func frame(at seconds: Double) async -> Frame? {
                let scale = still ? "scale='min(\(width),iw)':-2" : "scale=\(width):-2"
                let arguments = ["-hide_banner", "-loglevel", "error", "-ss", String(format: "%.3f", max(0, seconds))]
                    + (still ? ["-protocol_whitelist", "file"] : [])
                    + ["-i", url.path, "-frames:v", "1", "-vf", scale, "-q:v", "4",
                                 "-c:v", "mjpeg", "-f", "image2pipe", "pipe:1"]
                guard let result = try? await runner.run(executable: ffmpeg, arguments: arguments, timeout: 20),
                      result.exitCode == 0, let image = NSImage(data: result.stdout) else { return nil }
                return Frame(image: image, jpeg: result.stdout)
            }
            if let frame = await frame(at: time) { return frame }
            // Seek past the end of a short file: retry at the start.
            if time > 0, !Task.isCancelled, let frame = await frame(at: 0) { return frame }
        }
        guard !Task.isCancelled else { return nil }
        let options: [String: Any]? = still ? [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue] : nil
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url, options: options))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: width, height: width)
        if let image = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image {
            return Frame(image: NSImage(cgImage: image, size: .zero))
        }
        // Like the FFmpeg still path, permit short local clips when the preferred timestamp is beyond EOF.
        guard still, time > 0, !Task.isCancelled, let image = try? await generator.image(at: .zero).image else { return nil }
        return Frame(image: NSImage(cgImage: image, size: .zero))
    }

    nonisolated static func cacheKey(_ url: URL, seconds: Double?, width: Int) -> String {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let stamp = "\(url.path)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(values?.fileSize ?? 0)|\(Int(seconds ?? -1))|\(width)"
        return SHA256.hash(data: Data(stamp.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Deletes the least recently used files until the folder is under 80% of `limit`.
    nonisolated static func prune(directory: URL, limit: Int) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        var entries = files.compactMap { file -> (URL, Int, Date)? in
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return nil }
            return (file, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.1 }
        guard total > limit else { return }
        entries.sort { $0.2 < $1.2 }
        let target = limit * 4 / 5
        for (file, size, _) in entries where total > target {
            if (try? FileManager.default.removeItem(at: file)) != nil { total -= size }
        }
    }
}

/// Bounds concurrent thumbnail extraction; waiters resume in arrival order, and a
/// waiter whose task is cancelled leaves the queue at once.
actor ThumbnailExtractionGate {
    private let limit: Int
    private var running = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private var writes = 0
    private(set) var peak = 0

    init(limit: Int) { self.limit = max(1, limit) }

    /// True once a slot is held (pair it with `release`); false if the task was cancelled first.
    @discardableResult
    func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if running < limit { running += 1; peak = max(peak, running); return true }
        let id = UUID()
        let granted = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.leave(id) }
        }
        if granted { peak = max(peak, running) }
        return granted
    }

    private func leave(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }

    var queued: Int { waiters.count }

    /// Returns true every `pruneInterval` successful writes.
    @discardableResult
    func release(wrote: Bool = false) -> Bool {
        if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().continuation.resume(returning: true) }
        guard wrote else { return false }
        writes += 1
        return writes % FlayerThumbnailCache.pruneInterval == 0
    }
}
