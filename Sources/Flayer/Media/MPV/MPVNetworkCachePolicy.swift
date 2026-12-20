import Darwin
import Foundation

/// Per-file demuxer policy. A protocol by itself does not distinguish a live stream from a file.
struct MPVNetworkCachePolicy: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        enum Routing: Equatable, Sendable {
            case direct
            case cached(persistentWritable: Bool)
        }

        case unchanged, remoteFile, cachedRemoteFile, onDemandStream

        static func classify(_ url: URL, isLive: Bool, isKnownFile: Bool = false, isOnDemand: Bool = false,
                             isManifest: Bool = false,
                             routing: Routing = .direct) -> Self {
            guard !isLive, let scheme = url.scheme?.lowercased(),
                  ["http", "https", "dav", "davs", "ftp", "ftps", "sftp"].contains(scheme) else { return .unchanged }
            let ext = url.pathExtension.lowercased()
            if isManifest || ["m3u", "m3u8", "mpd"].contains(ext) {
                return isOnDemand ? .onDemandStream : .unchanged
            }
            switch routing {
            case .cached(let persistentWritable):
                return persistentWritable ? .cachedRemoteFile : .remoteFile
            case .direct:
                if isKnownFile || ["mp4", "m4v", "mov", "mkv", "webm", "avi", "mp3", "m4a", "flac", "wav", "ogg", "opus"].contains(ext) {
                    return .remoteFile
                }
                // A confirmed VOD with an opaque path may still be a progressive file. Check the
                // demuxer format and actual file size before using disk for it.
                return isOnDemand ? .remoteFile : .unchanged
            }
        }
    }

    static let defaultNetworkTimeout: TimeInterval = 15
    static let remoteFileNetworkTimeout: TimeInterval = 60
    static let remoteFileReadyTimeout: TimeInterval = 150
    static let cachedDefaultForwardMiB = 64
    static let cachedDefaultBackwardMiB = 32
    static let cachedDefaultCacheSeconds = 60
    static let cachedTargetSeconds = 120

    static func isHTTP(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// Average bitrate in bits per second from known file size and duration; nil when either is unknown or invalid.
    static func estimatedBitrateBitsPerSecond(fileBytes: Int64?, durationSeconds: Double?) -> Double? {
        guard let fileBytes, fileBytes > 0,
              let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 else { return nil }
        let bitrate = Double(fileBytes) * 8.0 / durationSeconds
        return bitrate.isFinite && bitrate > 0 ? bitrate : nil
    }

    /// Per-file 60 s network timeout applies to http(s) drive and remote files only.
    /// Local files, live streams, adaptive VOD manifests and non-http(s) protocols keep the global 15 s.
    static func usesExtendedNetworkTimeout(url: URL, source: Source) -> Bool {
        guard isHTTP(url) else { return false }
        return source == .remoteFile || source == .cachedRemoteFile
    }

    static func readyTimeout(isLocalFile: Bool, usesExtendedNetworkTimeout: Bool) -> TimeInterval {
        if isLocalFile { return 20 }
        return usesExtendedNetworkTimeout ? remoteFileReadyTimeout : 35
    }

    private static let mebibyte: UInt64 = 1_048_576
    private static let gibibyte: UInt64 = 1_024 * mebibyte
    let source: Source
    let forwardMiB: Int
    let backwardMiB: Int
    let cacheSeconds: Int?

    private static func memoryTier(for availableMemory: UInt64) -> (forwardMiB: Int, backwardMiB: Int) {
        // mpv defaults to 150 MiB ahead and 50 MiB back. Keep the total at 256 MiB under
        // pressure, at 512 MiB with 4 GiB reclaimable and at 1 GiB with 12 GiB reclaimable.
        switch availableMemory {
        case (12 * gibibyte)...: return (768, 256)
        case (4 * gibibyte)...: return (384, 128)
        default: return (192, 64)
        }
    }

    private static func bitrateForwardMiB(bitrateBitsPerSecond: Double?,
                                          minimumMiB: Int,
                                          maximumMiB: Int,
                                          targetSeconds: Int) -> Int? {
        guard let bitrate = bitrateBitsPerSecond, bitrate.isFinite, bitrate > 0 else { return nil }
        let bytesPerSecond = bitrate / 8.0
        let targetMiB = (bytesPerSecond * Double(targetSeconds)) / Double(mebibyte)
        // A positive bitrate so small that its target underflows to zero needs the floor, not the largest tier; only an infinite target is the ceiling.
        guard !targetMiB.isNaN else { return nil }
        if targetMiB.isInfinite || targetMiB >= Double(maximumMiB) { return maximumMiB }
        guard targetMiB > 0 else { return minimumMiB }
        return max(minimumMiB, min(maximumMiB, Int(targetMiB.rounded(.up))))
    }

    init?(source: Source, availableMemory: UInt64, isHTTP: Bool = true,
          estimatedBitrateBitsPerSecond: Double? = nil) {
        guard source != .unchanged else { return nil }
        self.source = source
        let tier = Self.memoryTier(for: availableMemory)
        switch source {
        case .unchanged:
            return nil
        case .cachedRemoteFile:
            // Flayer's persistent byte cache holds the disk copy. Without a bitrate estimate keep
            // the compact 64 MiB / 60 s default; with an estimate scale the forward budget to cover
            // the target window, clamped between 64 MiB and the remote-file memory tier.
            if let derived = Self.bitrateForwardMiB(bitrateBitsPerSecond: estimatedBitrateBitsPerSecond,
                                                    minimumMiB: Self.cachedDefaultForwardMiB,
                                                    maximumMiB: tier.forwardMiB,
                                                    targetSeconds: Self.cachedTargetSeconds) {
                forwardMiB = derived
                backwardMiB = Self.cachedDefaultBackwardMiB
                cacheSeconds = derived > Self.cachedDefaultForwardMiB
                    ? Self.cachedTargetSeconds
                    : Self.cachedDefaultCacheSeconds
            } else {
                (forwardMiB, backwardMiB, cacheSeconds) = (
                    Self.cachedDefaultForwardMiB,
                    Self.cachedDefaultBackwardMiB,
                    Self.cachedDefaultCacheSeconds
                )
            }
        case .remoteFile, .onDemandStream:
            (forwardMiB, backwardMiB) = tier
            cacheSeconds = (source == .remoteFile && isHTTP) ? 120 : nil
        }
    }

    var loadOptions: [String] {
        var options = ["cache=yes"]
        if let cacheSeconds { options.append("cache-secs=\(cacheSeconds)") }
        options += ["demuxer-max-bytes=\(forwardMiB)MiB", "demuxer-max-back-bytes=\(backwardMiB)MiB"]
        return options
    }

    func usesDisk(format: String?, seekable: Bool, duration: Double, sourceBytes: Double, availableDisk: UInt64) -> Bool {
        let memoryBudget = UInt64(forwardMiB + backwardMiB) * Self.mebibyte
        guard source == .remoteFile, seekable, duration.isFinite, duration >= 30 * 60,
              sourceBytes >= Double(memoryBudget), sourceBytes <= Double(2 * Self.gibibyte),
              availableDisk >= 4 * Self.gibibyte, let format else { return false }
        // The file cache is append-only. Use it for bounded progressive files with enough free space,
        // and only after reading the native demuxer result (an address suffix alone proves little).
        let progressive = ["mov", "mp4", "m4a", "quicktime", "mkv", "matroska", "webm", "avi", "mp3", "flac", "wav", "ogg"]
        return format.lowercased().split(separator: ",").contains { progressive.contains(String($0)) }
    }

    /// Snapshot of free and inactive pages. If the OS cannot report them, use the lowest tier.
    static func availableMemory() -> UInt64 {
        var stats = vm_statistics64_data_t()
        let capacity = MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(capacity)
        let host = mach_host_self()
        defer { _ = mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return (UInt64(stats.free_count) + UInt64(stats.inactive_count)) * UInt64(vm_kernel_page_size)
    }
}

/// One refinement per loaded item. Native demuxers need not have duration, size or bitrate at FILE_LOADED.
struct MPVCacheBudgetRefinement {
    enum State: Equatable { case beforeLoad, observing(until: TimeInterval), unchanged, updated, expired }
    private(set) var state: State = .beforeLoad
    let generation: UInt64
    let applied: MPVNetworkCachePolicy
    let availableMemory: UInt64
    let isHTTP: Bool

    mutating func begin(generation: UInt64, now: TimeInterval) {
        guard self.generation == generation, state == .beforeLoad else { return }
        state = .observing(until: now + 8)
    }

    /// A nil observation leaves the original budget untouched. Use a monotonic time supplied by the caller;
    /// once closed, a late notification (including one from another item) cannot reconfigure the player.
    mutating func observe(generation: UInt64, now: TimeInterval, bitrate: Double?) -> MPVNetworkCachePolicy? {
        guard self.generation == generation, case let .observing(deadline) = state else { return nil }
        guard now < deadline else { state = .expired; return nil }
        guard let bitrate, bitrate.isFinite, bitrate > 0,
              let policy = MPVNetworkCachePolicy(source: applied.source, availableMemory: availableMemory,
                                                 isHTTP: isHTTP, estimatedBitrateBitsPerSecond: bitrate) else { return nil }
        guard policy != applied else { state = .unchanged; return nil }
        state = .updated
        return policy
    }
}

/// Only the production app prepares a session. Core-only clients and test engines never touch it.
final class MPVNetworkCacheSession: @unchecked Sendable {
    static let app = MPVNetworkCacheSession()
    private let lock = NSLock()
    private var currentDirectory: URL?

    var directory: URL? { lock.withLock { currentDirectory } }

    func prepareForApplication() {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        prepare(at: caches.appendingPathComponent("Flayer/MPV Network Session", isDirectory: true),
                processID: getpid(), isRunning: { kill($0, 0) == 0 || errno == EPERM })
    }

    func prepare(at root: URL, processID: pid_t, isRunning: (pid_t) -> Bool) {
        lock.withLock {
            guard currentDirectory == nil else { return }
            let files = FileManager.default
            let session = root.appendingPathComponent(String(processID), isDirectory: true)
            do {
                try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                for entry in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                    guard let owner = pid_t(entry.lastPathComponent), owner > 0,
                          owner == processID || !isRunning(owner) else { continue }
                    try? files.removeItem(at: entry)
                }
                try files.createDirectory(at: session, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                currentDirectory = session
            } catch {
                // Cache faults must not make remote playback fail.
            }
        }
    }

    func finish() {
        lock.withLock {
            if let currentDirectory { try? FileManager.default.removeItem(at: currentDirectory) }
            currentDirectory = nil
        }
    }
}
