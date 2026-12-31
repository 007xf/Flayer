import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import os

/// Encodes sampled `RGBFrame`s into metadata-free JPEGs at most 480 px wide for `drive-frames` (spec 3.6, B9).
enum DriveFrameEncoder {
    static let maximumWidth = 480
    static let defaultQuality = 0.82

    static func encodeJPEG(_ frame: RGBFrame, maxWidth: Int = maximumWidth,
                           quality: Double = defaultQuality) -> (data: Data, width: Int, height: Int)? {
        guard let source = frame.cgImage else { return nil }
        let targetWidth = max(1, min(frame.width, maxWidth))
        let targetHeight = max(1, Int((Double(frame.height) * Double(targetWidth) / Double(frame.width)).rounded()))
        let image: CGImage
        if targetWidth == frame.width && targetHeight == frame.height {
            image = source
        } else {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: targetWidth, height: targetHeight, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            context.interpolationQuality = .high
            context.draw(source, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
            guard let scaled = context.makeImage() else { return nil }
            image = scaled
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        // Only pixel data and lossy quality: no EXIF, GPS, XMP, IPTC or path metadata.
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length > 0 else { return nil }
        return (output as Data, image.width, image.height)
    }

    static func dimensions(of imageData: Data) -> (width: Int, height: Int)? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(imageData as CFData, options as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              var width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              var height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if orientation >= 5 && orientation <= 8 { swap(&width, &height) }
        return (width, height)
    }
}

/// File-system abstraction for `DriveFrameCache` so tests can inject slow/blocking I/O
/// without touching real disk speed or sleeping.
protocol DriveFrameFileSystem: Sendable {
    func fileExists(atPath path: String) -> Bool
    func contentsOfDirectory(at url: URL) throws -> [URL]
    func createDirectory(at url: URL, attributes: [FileAttributeKey: Any]) throws
    func readData(at url: URL) throws -> Data
    func writePrivate(_ data: Data, to destination: URL) throws
    func removeItem(at url: URL) throws
    func moveItem(at src: URL, to dst: URL) throws
}

struct SystemDriveFrameFileSystem: DriveFrameFileSystem {
    func fileExists(atPath path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    func contentsOfDirectory(at url: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
    }

    func createDirectory(at url: URL, attributes: [FileAttributeKey: Any]) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: attributes)
    }

    func readData(at url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    func writePrivate(_ data: Data, to destination: URL) throws {
        let pending = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = pending.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)) }
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            let rc = pending.path.withCString { src in
                destination.path.withCString { dst in Darwin.rename(src, dst) }
            }
            guard rc == 0 else {
                try? FileManager.default.removeItem(at: pending)
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: pending)
            throw error
        }
    }

    func removeItem(at url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }

    func moveItem(at src: URL, to dst: URL) throws {
        try FileManager.default.moveItem(at: src, to: dst)
    }
}

/// Lock-free version snapshot read from the main actor without touching disk I/O locks (B-1 / S-8).
struct DriveFrameCacheVersion: Equatable, Sendable {
    var fullClearGeneration: Int = 0
    var sourceRemovalVersion: Int = 0
}

struct DriveFrameCacheDelta: Equatable, Sendable {
    var version: DriveFrameCacheVersion
    var fullClearOccurred: Bool
    var removedSourceHashes: Set<String>
}

/// Shared coordinator per `drive-frames` folder path so clears and per-drive removals from
/// `MediaLibrary`, `ArtworkStore`, `FlayerPreferencesStore` and `LiveDrivePictureService` stay synchronized.
///
/// Generation and per-source removal tracking live in `generationLock`, which is NEVER held across disk I/O,
/// so main-actor calls (`pictureStates`, `cachedState`, `status`) never block on `ioLock`.
private final class DriveFrameCacheCoordinator: @unchecked Sendable {
    struct GenerationState: Sendable {
        var fullClearGeneration = 0
        var sourceRemovalVersion = 0
        var recentRemovals: [(version: Int, sourceHash: String)] = []
    }

    private static let maxRemovalHistory = 128
    private static let tableLock = NSLock()
    nonisolated(unsafe) private static var instances: [String: DriveFrameCacheCoordinator] = [:]
    nonisolated(unsafe) private static var terminationObserverRegistered = false

    static func shared(for directory: URL) -> DriveFrameCacheCoordinator {
        let path = directory.standardizedFileURL.path
        tableLock.lock(); defer { tableLock.unlock() }
        if !terminationObserverRegistered {
            terminationObserverRegistered = true
            NotificationCenter.default.addObserver(
                forName: FlayerPlatformActions.appWillTerminateNotification, object: nil, queue: nil
            ) { _ in
                flushAllCoordinators()
            }
        }
        if let existing = instances[path] { return existing }
        let created = DriveFrameCacheCoordinator(directory: directory)
        instances[path] = created
        return created
    }

    static func flushAllCoordinators() {
        let all = tableLock.withLock { Array(instances.values) }
        for coordinator in all {
            coordinator.flushIfDirty(using: nil, deleteRetiredSynchronously: true)
        }
    }

    let directory: URL
    /// Protects ONLY generation counters and source-removal log; NEVER held during disk I/O.
    let generationLock = OSAllocatedUnfairLock(initialState: GenerationState())
    /// Protects removal observers; NEVER held during disk I/O.
    private let observerLock = OSAllocatedUnfairLock(initialState: [UUID: @Sendable (String) -> Void]())
    /// Protects full-clear observers (history/cache clear); NEVER held during disk I/O.
    private let fullClearObserverLock = OSAllocatedUnfairLock(initialState: [UUID: @Sendable () -> Void]())
    /// Protects disk I/O and the in-memory `index` snapshot. Never acquired by main-actor queries.
    let ioLock = NSLock()
    /// Serial utility queue for asynchronous folder retirement on full clear (tog:N6).
    let clearQueue = DispatchQueue(label: "flayer.drive-frames.clear", qos: .utility)

    var loaded = false
    var index = DriveFrameCache.Index()
    var dirty = false
    var didLaunchPurge = false
    var retiredUpToGeneration = 0
    var flushTask: Task<Void, Never>?
    var lastFileSystem: any DriveFrameFileSystem = SystemDriveFrameFileSystem()
    var lastPersistAllowed: (@Sendable () -> Bool)?
    /// Asynchronous deletion hook for retired folders outside app termination (test-injectable so tests can hold background deletion).
    var asyncRemoveRetired: @Sendable (URL) -> Void = { url in
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: url) }
    }

    init(directory: URL) {
        self.directory = directory
    }

    var currentGeneration: Int {
        generationLock.withLock { $0.fullClearGeneration }
    }

    var currentVersion: DriveFrameCacheVersion {
        generationLock.withLock {
            DriveFrameCacheVersion(fullClearGeneration: $0.fullClearGeneration,
                                   sourceRemovalVersion: $0.sourceRemovalVersion)
        }
    }

    func bumpFullClear() {
        generationLock.withLock {
            $0.fullClearGeneration &+= 1
            $0.recentRemovals.removeAll()
        }
    }

    func recordSourceRemoval(hash: String) {
        generationLock.withLock {
            $0.sourceRemovalVersion &+= 1
            $0.recentRemovals.append(($0.sourceRemovalVersion, hash))
            if $0.recentRemovals.count > Self.maxRemovalHistory {
                $0.recentRemovals.removeFirst($0.recentRemovals.count - Self.maxRemovalHistory)
            }
        }
    }

    func changes(since previous: DriveFrameCacheVersion) -> DriveFrameCacheDelta {
        generationLock.withLock { state in
            let current = DriveFrameCacheVersion(fullClearGeneration: state.fullClearGeneration,
                                                 sourceRemovalVersion: state.sourceRemovalVersion)
            if state.fullClearGeneration != previous.fullClearGeneration {
                return DriveFrameCacheDelta(version: current, fullClearOccurred: true, removedSourceHashes: [])
            }
            if state.sourceRemovalVersion == previous.sourceRemovalVersion {
                return DriveFrameCacheDelta(version: current, fullClearOccurred: false, removedSourceHashes: [])
            }
            let deltaCount = state.sourceRemovalVersion &- previous.sourceRemovalVersion
            if deltaCount < 0 || deltaCount > Self.maxRemovalHistory {
                return DriveFrameCacheDelta(version: current, fullClearOccurred: true, removedSourceHashes: [])
            }
            var hashes = Set<String>()
            for item in state.recentRemovals where item.version > previous.sourceRemovalVersion {
                hashes.insert(item.sourceHash)
            }
            return DriveFrameCacheDelta(version: current, fullClearOccurred: false, removedSourceHashes: hashes)
        }
    }

    func wasInvalidated(sourceHash: String, since expected: DriveFrameCacheVersion) -> Bool {
        generationLock.withLock { state in
            if state.fullClearGeneration != expected.fullClearGeneration { return true }
            if state.sourceRemovalVersion == expected.sourceRemovalVersion { return false }
            let deltaCount = state.sourceRemovalVersion &- expected.sourceRemovalVersion
            if deltaCount < 0 || deltaCount > Self.maxRemovalHistory { return true }
            return state.recentRemovals.contains { $0.version > expected.sourceRemovalVersion && $0.sourceHash == sourceHash }
        }
    }

    func addSourceRemovalObserver(_ observer: @escaping @Sendable (String) -> Void) -> UUID {
        let id = UUID()
        observerLock.withLock { $0[id] = observer }
        return id
    }

    func removeSourceRemovalObserver(_ id: UUID) {
        observerLock.withLock { _ = $0.removeValue(forKey: id) }
    }

    func notifySourceRemoved(hash: String) {
        let observers = observerLock.withLock { Array($0.values) }
        for observer in observers { observer(hash) }
    }

    func addFullClearObserver(_ observer: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        fullClearObserverLock.withLock { $0[id] = observer }
        return id
    }

    func removeFullClearObserver(_ id: UUID) {
        fullClearObserverLock.withLock { _ = $0.removeValue(forKey: id) }
    }

    func notifyFullClear() {
        let observers = fullClearObserverLock.withLock { Array($0.values) }
        for observer in observers { observer() }
    }

    func scheduleFlushLocked(delay: Duration, fileSystem: any DriveFrameFileSystem,
                             isPersistAllowed: (@Sendable () -> Bool)?,
                             sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                             onFlushFinished: (@Sendable () -> Void)? = nil) {
        lastFileSystem = fileSystem
        if let isPersistAllowed { lastPersistAllowed = isPersistAllowed }
        guard flushTask == nil else { return }
        flushTask = Task.detached(priority: .utility) { [weak self] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.flushIfDirty(using: nil, isPersistAllowed: nil)
            onFlushFinished?()
        }
    }

    func discardPendingFlush() {
        ioLock.withLock {
            flushTask?.cancel()
            flushTask = nil
            if dirty {
                dirty = false
                loaded = false
            }
        }
    }

    /// Retires the on-disk folder if `bumpFullClear()` advanced past `retiredUpToGeneration`.
    /// Must be called while holding `ioLock`.
    /// When `deleteSynchronously` is true (app termination), deletes the retired folder inline so no frames
    /// remain on disk after quit (bounded in size by the 200 MB cache cap, not by wall-clock time; any failure
    /// is retried at next launch by `removeRetiredFolders`).
    func retirePendingClearLocked(fileSystem: any DriveFrameFileSystem, deleteSynchronously: Bool = false) {
        let target = currentGeneration
        guard retiredUpToGeneration < target else { return }
        flushTask?.cancel()
        flushTask = nil
        dirty = false
        loaded = true
        index = DriveFrameCache.Index()
        if fileSystem.fileExists(atPath: directory.path) {
            let parent = directory.deletingLastPathComponent()
            let retired = parent.appendingPathComponent(DriveFrameCache.folderName + DriveFrameCache.retiredMarker + UUID().uuidString,
                                                        isDirectory: true)
            do {
                try fileSystem.moveItem(at: directory, to: retired)
                if deleteSynchronously {
                    try? fileSystem.removeItem(at: retired)
                } else {
                    asyncRemoveRetired(retired)
                }
            } catch {
                try? fileSystem.removeItem(at: directory)
            }
        }
        retiredUpToGeneration = target
    }

    private func deleteRetiredFoldersSynchronouslyLocked(fileSystem: any DriveFrameFileSystem) {
        let parent = directory.deletingLastPathComponent()
        let prefix = DriveFrameCache.folderName + DriveFrameCache.retiredMarker
        guard let urls = try? fileSystem.contentsOfDirectory(at: parent) else { return }
        for url in urls where url.lastPathComponent.hasPrefix(prefix) {
            // Retry once if a concurrent background delete removed a child mid-walk and left remnants behind.
            if (try? fileSystem.removeItem(at: url)) == nil, fileSystem.fileExists(atPath: url.path) {
                try? fileSystem.removeItem(at: url)
            }
        }
    }

    func flushIfDirty(using overrideFS: (any DriveFrameFileSystem)?,
                      isPersistAllowed: (@Sendable () -> Bool)? = nil,
                      deleteRetiredSynchronously: Bool = false) {
        ioLock.withLock {
            flushTask?.cancel()
            flushTask = nil
            let fs = overrideFS ?? lastFileSystem
            if retiredUpToGeneration < currentGeneration {
                retirePendingClearLocked(fileSystem: fs, deleteSynchronously: deleteRetiredSynchronously)
                if deleteRetiredSynchronously {
                    deleteRetiredFoldersSynchronouslyLocked(fileSystem: fs)
                }
                return
            }
            if deleteRetiredSynchronously {
                deleteRetiredFoldersSynchronouslyLocked(fileSystem: fs)
            }
            guard dirty else { return }
            let allowed = isPersistAllowed?() ?? lastPersistAllowed?() ?? true
            guard allowed else {
                // F4: history turned off while a debounced flush was pending — discard dirty state and write nothing.
                dirty = false
                loaded = false
                return
            }
            guard fs.fileExists(atPath: directory.path) else {
                dirty = false
                return
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(index) else { return }
            let indexURL = directory.appendingPathComponent("index.json")
            if (try? fs.writePrivate(data, to: indexURL)) != nil {
                dirty = false
            }
        }
    }
}

/// B9: disk cache `drive-frames` inside `ArtworkDirectories`.
///
/// - Stores 480 px wide JPEGs named `<cacheKey>.jpg` (SHA-256 hex digest of source, stable path, size and date).
/// - `index.json` records only SHA-256 hashes (`cacheKey` and `DriveBrowserSource.storageHash`), pixel dimensions,
///   byte size, picture kind, failure enum and timestamps — never a host, user name or path.
/// - Enforces a 200 MB least-recently-shown limit and 30-day launch expiry, plus 24 h failure memory.
/// - Keeps `index` in memory and flushes on a debounce (`defaultFlushDelay`, plus `flush()` at `endSession` / exit)
///   so scrolling cached tiles does not rewrite `index.json` on every hit.
/// - Generation / source-removal tracking uses a dedicated lock never held during disk I/O, so main-actor calls
///   never block on disk work.
/// - With `persistHistory == false`, nothing is ever written to disk (and no directory or index is created).
final class DriveFrameCache: @unchecked Sendable {
    static let folderName = "drive-frames"
    static let defaultByteLimit: Int64 = 200 * 1024 * 1024
    static let defaultMaxAge: TimeInterval = 30 * 86_400
    static let failureLifetime: TimeInterval = 24 * 3_600
    static let defaultFlushDelay: Duration = .seconds(5)
    fileprivate static let retiredMarker = ".retired-"

    struct FrameEntry: Codable, Equatable, Sendable {
        var sourceHash: String
        var kind: String
        var width: Int
        var height: Int
        var byteSize: Int64
        var lastShownAt: Date
    }

    struct FailureEntry: Codable, Equatable, Sendable {
        var sourceHash: String
        var failure: DrivePictureFailure
        var recordedAt: Date
        var expiresAt: Date
    }

    struct Index: Codable, Equatable, Sendable {
        var version: Int = 1
        var frames: [String: FrameEntry] = [:]
        var failures: [String: FailureEntry] = [:]

        init(version: Int = 1, frames: [String: FrameEntry] = [:], failures: [String: FailureEntry] = [:]) {
            self.version = version
            self.frames = frames
            self.failures = failures
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
            frames = (try? c.decodeIfPresent([String: FrameEntry].self, forKey: .frames)) ?? [:]
            failures = (try? c.decodeIfPresent([String: FailureEntry].self, forKey: .failures)) ?? [:]
        }
    }

    let directory: URL
    let byteLimit: Int64
    let maxAge: TimeInterval
    let flushDelay: Duration
    private let clock: @Sendable () -> Date
    private let fileSystem: any DriveFrameFileSystem
    private let defaultPersistAllowed: (@Sendable () -> Bool)?
    private let flushSleep: @Sendable (Duration) async throws -> Void
    private let onFlushFinished: (@Sendable () -> Void)?
    private let coordinator: DriveFrameCacheCoordinator

    init(directories: ArtworkDirectories, byteLimit: Int64 = DriveFrameCache.defaultByteLimit,
         maxAge: TimeInterval = DriveFrameCache.defaultMaxAge,
         flushDelay: Duration = DriveFrameCache.defaultFlushDelay,
         clock: @escaping @Sendable () -> Date = { Date() },
         fileSystem: any DriveFrameFileSystem = SystemDriveFrameFileSystem(),
         isPersistAllowed: (@Sendable () -> Bool)? = nil,
         flushSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         onFlushFinished: (@Sendable () -> Void)? = nil) {
        self.directory = directories.driveFrames
        self.byteLimit = max(1, byteLimit)
        self.maxAge = max(1, maxAge)
        self.flushDelay = flushDelay
        self.clock = clock
        self.fileSystem = fileSystem
        self.defaultPersistAllowed = isPersistAllowed
        self.flushSleep = flushSleep
        self.onFlushFinished = onFlushFinished
        self.coordinator = DriveFrameCacheCoordinator.shared(for: directories.driveFrames)
    }

    init(directory: URL, byteLimit: Int64 = DriveFrameCache.defaultByteLimit,
         maxAge: TimeInterval = DriveFrameCache.defaultMaxAge,
         flushDelay: Duration = DriveFrameCache.defaultFlushDelay,
         clock: @escaping @Sendable () -> Date = { Date() },
         fileSystem: any DriveFrameFileSystem = SystemDriveFrameFileSystem(),
         isPersistAllowed: (@Sendable () -> Bool)? = nil,
         flushSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         onFlushFinished: (@Sendable () -> Void)? = nil) {
        self.directory = directory
        self.byteLimit = max(1, byteLimit)
        self.maxAge = max(1, maxAge)
        self.flushDelay = flushDelay
        self.clock = clock
        self.fileSystem = fileSystem
        self.defaultPersistAllowed = isPersistAllowed
        self.flushSleep = flushSleep
        self.onFlushFinished = onFlushFinished
        self.coordinator = DriveFrameCacheCoordinator.shared(for: directory)
    }

    /// Reads the full-clear generation without touching `ioLock` (main-actor safe, never waits on disk work).
    var currentGeneration: Int {
        coordinator.currentGeneration
    }

    /// Reads the full-clear + per-source removal version without touching `ioLock`.
    var currentVersion: DriveFrameCacheVersion {
        coordinator.currentVersion
    }

    func changes(since previous: DriveFrameCacheVersion) -> DriveFrameCacheDelta {
        coordinator.changes(since: previous)
    }

    func observeSourceRemovals(_ observer: @escaping @Sendable (String) -> Void) -> UUID {
        coordinator.addSourceRemovalObserver(observer)
    }

    func removeSourceRemovalObserver(_ id: UUID) {
        coordinator.removeSourceRemovalObserver(id)
    }

    func observeFullClears(_ observer: @escaping @Sendable () -> Void) -> UUID {
        coordinator.addFullClearObserver(observer)
    }

    func removeFullClearObserver(_ id: UUID) {
        coordinator.removeFullClearObserver(id)
    }

    var indexURL: URL { directory.appendingPathComponent("index.json") }

    func frameURL(for cacheKey: String) -> URL? {
        guard Self.isDigest(cacheKey) else { return nil }
        return directory.appendingPathComponent(cacheKey + ".jpg")
    }

    enum StoredStillResult: Sendable {
        case found(picture: DrivePicture, file: URL)
        case absent
        case unavailable
    }

    /// Non-mutating frame lookup for a title still: never samples, fetches, ages the index,
    /// repairs a corrupt directory, or serves an online image as a consent-free frame.
    /// Run off the main actor; a caller with history off must withhold the file URL.
    func storedStill(for identity: DriveFileIdentity) -> (picture: DrivePicture, file: URL)? {
        if case .found(let picture, let file) = storedStillResult(for: identity) {
            return (picture, file)
        }
        return nil
    }

    /// Distinguishes an absent stored frame from a corrupt/unreadable cache file or recorded frame failure.
    func storedStillResult(for identity: DriveFileIdentity) -> StoredStillResult {
        guard identity.mayReuseFileFrame, let file = frameURL(for: identity.cacheKey) else { return .absent }
        guard !Task.isCancelled else { return .unavailable }
        let key = identity.cacheKey, source = identity.source.storageHash, version = coordinator.currentVersion
        return coordinator.ioLock.withLock {
            guard coordinator.retiredUpToGeneration == version.fullClearGeneration,
                  !coordinator.wasInvalidated(sourceHash: source, since: version) else { return .unavailable }
            let index: Index
            if coordinator.loaded {
                index = coordinator.index
            } else {
                // loadLocked() would purge an invalid index; a still subscription is read-only here.
                guard fileSystem.fileExists(atPath: indexURL.path) else { return .absent }
                guard let raw = try? fileSystem.readData(at: indexURL),
                      let disk = try? JSONDecoder().decode(Index.self, from: raw) else { return .unavailable }
                index = disk
            }
            if let entry = index.frames[key], entry.sourceHash == source, entry.lastShownAt > clock().addingTimeInterval(-maxAge),
               let kind = DrivePictureKind(rawValue: entry.kind), [.driveFrame, .shareFrame, .cachedBytesFrame].contains(kind) {
                guard let data = try? fileSystem.readData(at: file), let size = DriveFrameEncoder.dimensions(of: data),
                      size.width <= DriveFrameEncoder.maximumWidth, !Task.isCancelled,
                      !coordinator.wasInvalidated(sourceHash: source, since: version) else { return .unavailable }
                return .found(picture: DrivePicture(kind: kind, imageData: data, pixelWidth: size.width, pixelHeight: size.height,
                                                    cacheKey: "drive-frame:" + key), file: file)
            }
            if let failure = index.failures[key], failure.sourceHash == source, failure.expiresAt > clock() {
                return .unavailable
            }
            return .absent
        }
    }

    /// Flushes any dirty in-memory index updates to `index.json`, honoring `isPersistAllowed` (F4).
    /// Safe to call at `endSession` or app exit.
    func flush(isPersistAllowed: (@Sendable () -> Bool)? = nil) {
        coordinator.flushIfDirty(using: fileSystem, isPersistAllowed: isPersistAllowed ?? defaultPersistAllowed)
    }

    /// Cancels any pending debounced index flush and discards the dirty flag (called when history turns off — F4).
    func discardPendingFlush() {
        coordinator.discardPendingFlush()
    }

    /// Runs `purgeExpired()` at most once per process for this cache directory.
    @discardableResult
    func purgeExpiredOnceAtLaunch() -> Int {
        let shouldRun = coordinator.ioLock.withLock { () -> Bool in
            guard !coordinator.didLaunchPurge else { return false }
            coordinator.didLaunchPurge = true
            return true
        }
        guard shouldRun else { return 0 }
        return purgeExpired()
    }

    /// Launch-time expiry and orphan cleanup. Does nothing (and creates nothing) when the folder does not exist.
    @discardableResult
    func purgeExpired() -> Int {
        removeRetiredFolders()
        return coordinator.ioLock.withLock {
            applyPendingClearLocked()
            guard fileSystem.fileExists(atPath: directory.path) else {
                coordinator.loaded = true
                coordinator.index = Index()
                coordinator.dirty = false
                return 0
            }
            loadLocked()
            let now = clock()
            let cutoff = now.addingTimeInterval(-maxAge)
            var removed = 0
            var dirty = false

            for (key, entry) in coordinator.index.frames {
                let file = directory.appendingPathComponent(key + ".jpg")
                if !Self.isDigest(key) || entry.lastShownAt <= cutoff || !fileSystem.fileExists(atPath: file.path) {
                    if Self.isDigest(key) { try? fileSystem.removeItem(at: file) }
                    coordinator.index.frames.removeValue(forKey: key)
                    removed += 1
                    dirty = true
                }
            }
            for (key, entry) in coordinator.index.failures where !Self.isDigest(key) || entry.expiresAt <= now {
                coordinator.index.failures.removeValue(forKey: key)
                dirty = true
            }
            if let urls = try? fileSystem.contentsOfDirectory(at: directory) {
                for url in urls {
                    let name = url.lastPathComponent
                    if name == "index.json" { continue }
                    if name.hasSuffix(".jpg") {
                        let key = String(name.dropLast(4))
                        if !Self.isDigest(key) || coordinator.index.frames[key] == nil {
                            try? fileSystem.removeItem(at: url)
                            removed += 1
                        }
                    } else if name.hasPrefix("index.pending") || name.contains(".tmp-") {
                        try? fileSystem.removeItem(at: url)
                    }
                }
            }
            if evictLocked(keeping: nil) > 0 { dirty = true }
            if dirty || coordinator.dirty {
                if fileSystem.fileExists(atPath: indexURL.path) || !coordinator.index.frames.isEmpty || !coordinator.index.failures.isEmpty {
                    writeIndexImmediatelyLocked()
                } else {
                    coordinator.dirty = false
                }
            }
            return removed
        }
    }

    /// Reads a cached frame from disk. When `persistHistory` is true, updates `lastShownAt` in memory and
    /// schedules a debounced index flush (never rewriting `index.json` synchronously per hit); when false,
    /// performs zero disk writes.
    func loadFrame(for identity: DriveFileIdentity, persistHistory: Bool,
                   isPersistAllowed: (@Sendable () -> Bool)? = nil) -> DrivePicture? {
        let key = identity.cacheKey
        guard Self.isDigest(key), identity.mayReuseFileFrame else { return nil }
        let persistCheck = isPersistAllowed ?? defaultPersistAllowed
        return coordinator.ioLock.withLock {
            applyPendingClearLocked()
            guard fileSystem.fileExists(atPath: directory.path) else { return nil }
            loadLocked()
            guard var entry = coordinator.index.frames[key] else { return nil }
            let now = clock()
            let canWrite = persistHistory && (persistCheck?() ?? true)
            if entry.lastShownAt <= now.addingTimeInterval(-maxAge) {
                if canWrite {
                    try? fileSystem.removeItem(at: directory.appendingPathComponent(key + ".jpg"))
                    coordinator.index.frames.removeValue(forKey: key)
                    markDirtyLocked(isPersistAllowed: persistCheck)
                }
                return nil
            }
            let file = directory.appendingPathComponent(key + ".jpg")
            guard let data = try? fileSystem.readData(at: file), !data.isEmpty else {
                if canWrite {
                    coordinator.index.frames.removeValue(forKey: key)
                    markDirtyLocked(isPersistAllowed: persistCheck)
                }
                return nil
            }
            if canWrite {
                entry.lastShownAt = now
                coordinator.index.frames[key] = entry
                markDirtyLocked(isPersistAllowed: persistCheck)
            }
            let kind = DrivePictureKind(rawValue: entry.kind)
                ?? (identity.source.isRemote ? .driveFrame : .shareFrame)
            return DrivePicture(kind: kind, imageData: data, pixelWidth: entry.width, pixelHeight: entry.height,
                                cacheKey: "drive-frame:" + key)
        }
    }

    /// Stores a JPEG frame under `<cacheKey>.jpg` and enforces the least-recently-shown byte cap.
    /// With `persistHistory == false` (or `isPersistAllowed` returning false), writes nothing and returns false.
    @discardableResult
    func storeFrame(_ picture: DrivePicture, for identity: DriveFileIdentity, persistHistory: Bool,
                    ifGeneration expected: Int? = nil,
                    ifVersion expectedVersion: DriveFrameCacheVersion? = nil,
                    isPersistAllowed: (@Sendable () -> Bool)? = nil,
                    isFlushAllowed: (@Sendable () -> Bool)? = nil) -> Bool {
        let persistCheck = isPersistAllowed ?? defaultPersistAllowed
        let flushCheck = isFlushAllowed ?? persistCheck
        guard persistHistory, persistCheck?() ?? true,
              identity.mayReuseFileFrame else { return false }
        let key = identity.cacheKey
        let sourceHash = identity.source.storageHash
        guard Self.isDigest(key), !picture.imageData.isEmpty else { return false }
        return coordinator.ioLock.withLock {
            applyPendingClearLocked()
            guard persistCheck?() ?? true else { return false }
            if let expected, expected != coordinator.currentGeneration { return false }
            if let expectedVersion, coordinator.wasInvalidated(sourceHash: sourceHash, since: expectedVersion) {
                return false
            }
            loadLocked()
            do {
                try ensureDirectoryLocked()
                let file = directory.appendingPathComponent(key + ".jpg")
                try fileSystem.writePrivate(picture.imageData, to: file)
                let now = clock()
                coordinator.index.frames[key] = FrameEntry(
                    sourceHash: sourceHash,
                    kind: picture.kind.rawValue,
                    width: picture.pixelWidth,
                    height: picture.pixelHeight,
                    byteSize: Int64(picture.imageData.count),
                    lastShownAt: now
                )
                coordinator.index.failures.removeValue(forKey: key)
                _ = evictLocked(keeping: key)
                markDirtyLocked(isPersistAllowed: flushCheck)
                return true
            } catch {
                return false
            }
        }
    }

    /// Reads an unexpired 24 h failure for `identity` without writing to disk.
    func failure(for identity: DriveFileIdentity) -> DrivePictureFailure? {
        failureEntry(for: identity)?.failure
    }

    /// Reads an unexpired 24 h failure entry (including its original `expiresAt`) without writing to disk.
    func failureEntry(for identity: DriveFileIdentity) -> FailureEntry? {
        guard identity.hasUsableFrameScope else { return nil }
        let key = identity.cacheKey
        guard Self.isDigest(key) else { return nil }
        return coordinator.ioLock.withLock {
            applyPendingClearLocked()
            guard fileSystem.fileExists(atPath: directory.path) else { return nil }
            loadLocked()
            guard let entry = coordinator.index.failures[key], entry.expiresAt > clock() else { return nil }
            return entry
        }
    }

    /// Persists a 24 h failure for `identity` and prunes expired failure rows. No-op with `persistHistory == false`.
    func recordFailure(_ failure: DrivePictureFailure, for identity: DriveFileIdentity, persistHistory: Bool,
                       ifGeneration expected: Int? = nil,
                       ifVersion expectedVersion: DriveFrameCacheVersion? = nil,
                       isPersistAllowed: (@Sendable () -> Bool)? = nil,
                       isFlushAllowed: (@Sendable () -> Bool)? = nil) {
        guard identity.hasUsableFrameScope else { return }
        let persistCheck = isPersistAllowed ?? defaultPersistAllowed
        let flushCheck = isFlushAllowed ?? persistCheck
        guard persistHistory, persistCheck?() ?? true else { return }
        let key = identity.cacheKey
        let sourceHash = identity.source.storageHash
        guard Self.isDigest(key) else { return }
        coordinator.ioLock.withLock {
            applyPendingClearLocked()
            guard persistCheck?() ?? true else { return }
            if let expected, expected != coordinator.currentGeneration { return }
            if let expectedVersion, coordinator.wasInvalidated(sourceHash: sourceHash, since: expectedVersion) {
                return
            }
            loadLocked()
            do {
                try ensureDirectoryLocked()
                let now = clock()
                // Prune expired failure rows whenever a new failure is recorded (pct:S3).
                coordinator.index.failures = coordinator.index.failures.filter { $0.value.expiresAt > now }
                coordinator.index.failures[key] = FailureEntry(
                    sourceHash: sourceHash,
                    failure: failure,
                    recordedAt: now,
                    expiresAt: now.addingTimeInterval(Self.failureLifetime)
                )
                markDirtyLocked(isPersistAllowed: flushCheck)
            } catch {
                return
            }
        }
    }

    /// Clears persisted failure memory for specific identities (`readAgain`).
    /// Removals always reach `index.json` immediately regardless of `persistHistory` so a cleared failure
    /// cannot come back on relaunch (core:S-1). When `isPersistAllowed` says history is off, writes a
    /// removal-only update derived from the on-disk `index.json` so pending in-memory additions from before
    /// the switch never reach disk (F-1).
    func clearFailures(for cacheKeys: [String], isPersistAllowed: (@Sendable () -> Bool)? = nil) {
        guard !cacheKeys.isEmpty else { return }
        coordinator.ioLock.withLock {
            applyPendingClearLocked()
            guard fileSystem.fileExists(atPath: directory.path) else { return }
            loadLocked()
            var changedInMemory = false
            for key in cacheKeys where coordinator.index.failures.removeValue(forKey: key) != nil {
                changedInMemory = true
            }
            let allowed = (isPersistAllowed ?? defaultPersistAllowed ?? coordinator.lastPersistAllowed)?() ?? true
            if allowed {
                if changedInMemory { writeIndexImmediatelyLocked() }
            } else {
                writeRemovalOnlyIndexLocked { diskIndex in
                    var removed = false
                    for key in cacheKeys where diskIndex.failures.removeValue(forKey: key) != nil {
                        removed = true
                    }
                    return removed
                }
            }
        }
    }

    /// Removes every cached frame and failure belonging to one drive, share or volume.
    /// Bumps the per-source removal version ONLY when at least one entry was actually removed (S-8),
    /// and never bumps the full-clear generation (so other drives' 24 h failure memory stays intact).
    @discardableResult
    func removeSource(_ source: DriveBrowserSource, isPersistAllowed: (@Sendable () -> Bool)? = nil) -> Bool {
        let hash = source.storageHash
        let removedAny: Bool = coordinator.ioLock.withLock {
            applyPendingClearLocked()
            guard fileSystem.fileExists(atPath: directory.path) else {
                coordinator.loaded = true
                coordinator.index = Index()
                coordinator.dirty = false
                return false
            }
            loadLocked()
            var changed = false
            for (key, entry) in coordinator.index.frames where entry.sourceHash == hash {
                if Self.isDigest(key) {
                    try? fileSystem.removeItem(at: directory.appendingPathComponent(key + ".jpg"))
                }
                coordinator.index.frames.removeValue(forKey: key)
                changed = true
            }
            for (key, entry) in coordinator.index.failures where entry.sourceHash == hash {
                coordinator.index.failures.removeValue(forKey: key)
                changed = true
            }
            let allowed = (isPersistAllowed ?? defaultPersistAllowed ?? coordinator.lastPersistAllowed)?() ?? true
            if allowed {
                if changed {
                    coordinator.recordSourceRemoval(hash: hash)
                    writeIndexImmediatelyLocked()
                }
            } else {
                var diskChanged = false
                writeRemovalOnlyIndexLocked { diskIndex in
                    var removed = false
                    for (key, entry) in diskIndex.frames where entry.sourceHash == hash {
                        if Self.isDigest(key) {
                            try? fileSystem.removeItem(at: directory.appendingPathComponent(key + ".jpg"))
                        }
                        diskIndex.frames.removeValue(forKey: key)
                        removed = true
                    }
                    for (key, entry) in diskIndex.failures where entry.sourceHash == hash {
                        diskIndex.failures.removeValue(forKey: key)
                        removed = true
                    }
                    diskChanged = removed
                    return removed
                }
                if changed || diskChanged {
                    coordinator.recordSourceRemoval(hash: hash)
                }
                changed = changed || diskChanged
            }
            return changed
        }
        // Notify live picture services to drop queued reads and memory entries for THIS source only (S-8 / N-4).
        coordinator.notifySourceRemoved(hash: hash)
        return removedAny
    }

    /// Retires the on-disk folder if `bumpFullClear()` advanced past `retiredUpToGeneration`.
    /// Must be called while holding `coordinator.ioLock`.
    private func applyPendingClearLocked() {
        coordinator.lastFileSystem = fileSystem
        coordinator.retirePendingClearLocked(fileSystem: fileSystem)
    }

    /// Empties the entire `drive-frames` folder synchronously (bumping the lock-free full-clear generation first).
    func clear() {
        coordinator.bumpFullClear()
        coordinator.ioLock.withLock {
            applyPendingClearLocked()
        }
        coordinator.notifyFullClear()
    }

    /// Non-blocking full clear for main-thread callers (tog:N6): bumps the lock-free generation immediately
    /// and moves `ioLock` acquisition plus folder retirement onto the utility disk queue.
    func clearAsync() {
        coordinator.bumpFullClear()
        let cache = self
        coordinator.clearQueue.async {
            cache.coordinator.ioLock.withLock {
                cache.applyPendingClearLocked()
            }
        }
        coordinator.notifyFullClear()
    }

    /// Waits until any asynchronous `clearAsync()` retirement queued for this folder has finished (tests only).
    func drainClearQueueForTesting() {
        coordinator.clearQueue.sync {}
    }

    /// Enqueues a barrier block onto the clear queue (tests only) so tests can verify quit-flush retirement while clearQueue is busy.
    func enqueueOnClearQueueForTesting(_ block: @escaping @Sendable () -> Void) {
        coordinator.clearQueue.async(execute: block)
    }

    /// Runs the `willTerminate` flush path across all registered coordinators (tests only).
    static func flushAllForTesting() {
        DriveFrameCacheCoordinator.flushAllCoordinators()
    }

    /// Test-only: overrides the asynchronous background deletion of a retired folder so tests can
    /// hold back background deletion when verifying synchronous quit cleanup.
    func setAsyncRemoveRetiredForTesting(_ handler: (@Sendable (URL) -> Void)?) {
        coordinator.ioLock.withLock {
            coordinator.asyncRemoveRetired = handler ?? { url in
                DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    var totalBytes: Int64 {
        coordinator.ioLock.withLock {
            applyPendingClearLocked()
            guard fileSystem.fileExists(atPath: directory.path) else { return 0 }
            loadLocked()
            return coordinator.index.frames.values.reduce(0) { $0 + max(0, $1.byteSize) }
        }
    }

    var frameCount: Int {
        coordinator.ioLock.withLock {
            applyPendingClearLocked()
            guard fileSystem.fileExists(atPath: directory.path) else { return 0 }
            loadLocked()
            return coordinator.index.frames.count
        }
    }

    var failureCount: Int {
        coordinator.ioLock.withLock {
            applyPendingClearLocked()
            guard fileSystem.fileExists(atPath: directory.path) else { return 0 }
            loadLocked()
            return coordinator.index.failures.count
        }
    }

    static func clear(in directories: ArtworkDirectories,
                      driveCoordinator: RemoteDrivePictureCoordinator = .shared) {
        DriveFrameCache(directories: directories).clearAsync()
        // live:F5: reset process-wide slow-drive backoff even when no drive browser is currently open.
        driveCoordinator.resetAllBackoffsAndNotify()
    }

    static func removeSource(_ source: DriveBrowserSource, in directories: ArtworkDirectories,
                             driveCoordinator: RemoteDrivePictureCoordinator = .shared) {
        _ = DriveFrameCache(directories: directories).removeSource(source)
        if case .remote(let driveID) = source {
            driveCoordinator.resetDriveAndNotify(driveID)
        }
    }

    static func discardPendingFlush(in directories: ArtworkDirectories) {
        DriveFrameCache(directories: directories).discardPendingFlush()
    }

    // MARK: Internals (must hold coordinator.ioLock)

    private func loadLocked() {
        guard !coordinator.loaded else { return }
        coordinator.loaded = true
        guard fileSystem.fileExists(atPath: indexURL.path) else {
            coordinator.index = Index()
            return
        }
        guard let data = try? fileSystem.readData(at: indexURL),
              let decoded = try? JSONDecoder().decode(Index.self, from: data) else {
            // Corrupt index (pct:S2): remove untracked .jpg, .tmp- and corrupt index.json so no
            // unaccounted files remain outside the 200 MB cap or invisible to removeSource.
            purgeCorruptDirectoryLocked()
            coordinator.index = Index()
            coordinator.dirty = false
            return
        }
        coordinator.index = decoded
    }

    private func purgeCorruptDirectoryLocked() {
        if let urls = try? fileSystem.contentsOfDirectory(at: directory) {
            for url in urls {
                let name = url.lastPathComponent
                if name == "index.json" || name.hasSuffix(".jpg")
                    || name.hasPrefix("index.pending") || name.contains(".tmp-") {
                    try? fileSystem.removeItem(at: url)
                }
            }
        } else {
            try? fileSystem.removeItem(at: indexURL)
        }
    }

    private func ensureDirectoryLocked() throws {
        let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        if !fileSystem.fileExists(atPath: directory.path) {
            try fileSystem.createDirectory(at: directory, attributes: permissions)
        }
    }

    @discardableResult
    private func evictLocked(keeping kept: String?) -> Int {
        var total = coordinator.index.frames.values.reduce(Int64(0)) { $0 + max(0, $1.byteSize) }
        guard total > byteLimit else { return 0 }
        let ordered = coordinator.index.frames.sorted { lhs, rhs in
            if lhs.value.lastShownAt == rhs.value.lastShownAt { return lhs.key < rhs.key }
            return lhs.value.lastShownAt < rhs.value.lastShownAt
        }
        var evicted = 0
        for (key, entry) in ordered where total > byteLimit {
            if key == kept { continue }
            if Self.isDigest(key) {
                try? fileSystem.removeItem(at: directory.appendingPathComponent(key + ".jpg"))
            }
            coordinator.index.frames.removeValue(forKey: key)
            total -= max(0, entry.byteSize)
            evicted += 1
        }
        return evicted
    }

    private func markDirtyLocked(isPersistAllowed: (@Sendable () -> Bool)? = nil) {
        coordinator.dirty = true
        coordinator.scheduleFlushLocked(delay: flushDelay, fileSystem: fileSystem,
                                        isPersistAllowed: isPersistAllowed ?? defaultPersistAllowed,
                                        sleep: flushSleep, onFlushFinished: onFlushFinished)
    }

    private func writeIndexImmediatelyLocked() {
        coordinator.flushTask?.cancel()
        coordinator.flushTask = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(coordinator.index) else { return }
        if (try? fileSystem.writePrivate(data, to: indexURL)) != nil {
            coordinator.dirty = false
        }
    }

    /// Reads the on-disk `index.json`, applies a removal-only mutation, and writes it back without ever
    /// flushing unrelated pending additions from `coordinator.index` (F-1).
    private func writeRemovalOnlyIndexLocked(_ mutate: (inout Index) -> Bool) {
        coordinator.flushTask?.cancel()
        coordinator.flushTask = nil
        coordinator.dirty = false
        guard fileSystem.fileExists(atPath: indexURL.path),
              let data = try? fileSystem.readData(at: indexURL),
              var diskIndex = try? JSONDecoder().decode(Index.self, from: data) else {
            return
        }
        guard mutate(&diskIndex) else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(diskIndex) else { return }
        _ = try? fileSystem.writePrivate(encoded, to: indexURL)
    }

    private func removeRetiredFolders() {
        let parent = directory.deletingLastPathComponent()
        let prefix = Self.folderName + Self.retiredMarker
        guard let urls = try? fileSystem.contentsOfDirectory(at: parent) else { return }
        let stale = urls.filter { $0.lastPathComponent.hasPrefix(prefix) }
        guard !stale.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            for url in stale { try? FileManager.default.removeItem(at: url) }
        }
    }

    static func isDigest(_ name: String) -> Bool {
        name.utf8.count == 64 && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
