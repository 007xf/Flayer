import Foundation
import CryptoKit

/// Compatibility conversion for the legacy AVFoundation surface. The libmpv
/// backend decodes original files, retaining their tracks and ASS without conversion.
public enum FFmpegTranscoder {
    public static let fallbackExtensions: Set<String> = [
        "mkv", "mk3d", "avi", "flv", "f4v", "wmv", "asf", "rm", "rmvb", "ra",
        "ts", "m2ts", "mts", "vob", "ifo", "ogv", "ogm", "ogg",
        "ape", "wv", "mpc", "tta", "dts", "ac3", "eac3", "truehd", "mlp",
        "mxf", "wtv", "dvr-ms", "amr", "au", "snd", "mid", "midi"
    ]
    public struct Result: Sendable {
        public let outputURL: URL
        public let cached: Bool
        public let audioOnly: Bool
    }
    public enum TranscodeError: LocalizedError {
        case ffmpegMissing(String), failed(String), liveSourceRequiresMPV, networkSourceRequiresMPV, sourceChanged
        public var errorDescription: String? {
            switch self {
            case .ffmpegMissing: return "FFmpeg is unavailable; configure its executable path."
            case .failed(let message): return "FFmpeg compatibility conversion failed: \(message)"
            case .liveSourceRequiresMPV: return "This live protocol requires libmpv; whole-file conversion is disabled for live streams."
            case .networkSourceRequiresMPV: return "Network compatibility conversion is disabled. Use the mpv playback engine."
            case .sourceChanged: return "The source file changed during conversion. Open it again."
            }
        }
    }
    private struct Manifest: Codable { let key: String; let bytes: Int64 }
    private static let publisher = CachePublisher()
    private static let conversions = ConversionPool()
    private struct FlightKey: Hashable, Sendable { let output: URL; let timeout: UInt64 }

    /// One local converter per output fingerprint, destination and process timeout.
    /// Cancellation releases only that subscriber, and terminates the process when nobody needs it.
    private actor ConversionPool {
        struct Flight {
            let id: UUID
            let job: Task<Void, Never>
            var waiters: [UUID: CheckedContinuation<Result, Error>]
        }
        private var flights: [FlightKey: Flight] = [:]
        func subscribers(for key: FlightKey) -> Int { flights[key]?.waiters.count ?? 0 }

        func value(for key: FlightKey, operation: @escaping @Sendable () async throws -> Result) async throws -> Result {
            let waiter = UUID()
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    if flights[key] != nil {
                        flights[key]?.waiters[waiter] = continuation
                        return
                    }
                    let id = UUID()
                    let job = Task {
                        let result: Swift.Result<Result, Error>
                        do { try Task.checkCancellation(); result = .success(try await operation()) }
                        catch { result = .failure(error) }
                        finish(key, id: id, result: result)
                    }
                    flights[key] = Flight(id: id, job: job, waiters: [waiter:continuation])
                }
            } onCancel: { Task { await self.withdraw(waiter, from: key) } }
        }

        private func withdraw(_ waiter: UUID, from key: FlightKey) {
            guard let continuation = flights[key]?.waiters.removeValue(forKey: waiter) else { return }
            if flights[key]?.waiters.isEmpty == true { flights.removeValue(forKey: key)?.job.cancel() }
            continuation.resume(throwing: CancellationError())
        }
        private func finish(_ key: FlightKey, id: UUID, result: Swift.Result<Result, Error>) {
            guard flights[key]?.id == id, let flight = flights.removeValue(forKey:key) else { return }
            for continuation in flight.waiters.values { continuation.resume(with: result) }
        }
    }

    // A boring, read-only count keyed by a test's unique output lets a cancellation test
    // synchronize both independent subscribers without wall-clock sleeps.
    static func subscriberCount(output: URL, timeout: TimeInterval) async -> Int {
        await conversions.subscribers(for: FlightKey(output: output.standardizedFileURL, timeout: timeout.bitPattern))
    }

    public static func shouldTranscode(url: URL, metadata: MediaMetadata?) -> Bool {
        guard url.isFileURL else { return false }
        if fallbackExtensions.contains(url.pathExtension.lowercased()) { return true }
        if let metadata, metadata.videoTracks.isEmpty && metadata.audioTracks.isEmpty { return true }
        return false
    }
    public static func isAudioOnly(url: URL, metadata: MediaMetadata?) -> Bool {
        if let metadata, !metadata.videoTracks.isEmpty || !metadata.audioTracks.isEmpty {
            return metadata.videoTracks.isEmpty && !metadata.audioTracks.isEmpty
        }
        return ["ape", "wv", "mpc", "tta", "dts", "ac3", "eac3", "ra", "amr", "au", "mid", "midi"].contains(url.pathExtension.lowercased())
    }
    public static func transcode(source: URL, ffmpegPath: String = BackendToolLocator.executable("ffmpeg")?.path ?? "",
                                 audioOnly: Bool) async throws -> Result {
        try await transcode(source: MediaSource(url: source, kind: source.isFileURL ? .file : .url),
                            ffmpegPath: ffmpegPath, audioOnly: audioOnly)
    }
    public static func transcode(source: MediaSource, ffmpegPath: String,
                                 audioOnly: Bool, cacheDirectory: URL? = nil,
                                 timeout: TimeInterval = 3600) async throws -> Result {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ffmpegPath) else { throw TranscodeError.ffmpegMissing(ffmpegPath) }
        guard !source.isLiveStream else { throw TranscodeError.liveSourceRequiresMPV }
        guard source.url.isFileURL else { throw TranscodeError.networkSourceRequiresMPV }
        try Task.checkCancellation()
        let base = cacheDirectory ?? defaultCacheDirectory
        try fm.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Remote streams can change without a file mtime. Never reuse their cache.
        let key = try cacheKey(source: source.url, audioOnly: audioOnly, ffmpegPath: ffmpegPath)
        let output = base.appendingPathComponent(key + (audioOnly ? ".m4a" : ".mp4"))
        let manifestURL = base.appendingPathComponent(key + ".json")
        if validCached(output, manifestURL, key: key) {
            return Result(outputURL: output, cached: true, audioOnly: audioOnly)
        }
        let flight = FlightKey(output: output.standardizedFileURL, timeout: timeout.bitPattern)
        return try await conversions.value(for: flight) {
            try await convertLocal(source: source, ffmpegPath: ffmpegPath, audioOnly: audioOnly,
                                   base: base, output: output, manifestURL: manifestURL, key: key, timeout: timeout)
        }
    }

    private static func convertLocal(source: MediaSource, ffmpegPath: String, audioOnly: Bool,
                                     base: URL, output: URL, manifestURL: URL, key: String, timeout: TimeInterval) async throws -> Result {
        // A previous job may have published between the caller's lookup and registration.
        try Task.checkCancellation()
        let fm = FileManager.default
        if validCached(output, manifestURL, key: key) {
            return Result(outputURL: output, cached: true, audioOnly: audioOnly)
        }
        let staging = base.appendingPathComponent(".partial-" + UUID().uuidString + (audioOnly ? ".m4a" : ".mp4"))
        defer { try? fm.removeItem(at: staging) }
        var arguments = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error"]
        // The outer guard rejects remote/live sources before creating any job or output.
        arguments += ["-i", source.url.path]
        if audioOnly {
            arguments += ["-vn", "-map", "0:a?", "-c:a", "aac", "-b:a", "256k"]
        } else {
            arguments += ["-map", "0:v:0?", "-map", "0:a?", "-c:v", "h264_videotoolbox",
                          "-b:v", "12M", "-maxrate", "20M", "-bufsize", "24M",
                          "-c:a", "aac", "-b:a", "192k", "-max_muxing_queue_size", "4096"]
        }
        arguments += ["-map_metadata", "0", "-map_chapters", "0", "-movflags", "+faststart", staging.path]
        let result = try await BackendProcess.run(executable: URL(fileURLWithPath: ffmpegPath),
                                                  arguments: arguments, timeout: timeout)
        try Task.checkCancellation()
        guard result.status == 0, let bytes = fileBytes(staging), bytes > 0 else {
            // stderr may contain signed URLs/headers; do not expose it in public errors.
            throw TranscodeError.failed("exit code \(result.status)")
        }
        if source.url.isFileURL {
            guard try cacheKey(source: source.url, audioOnly: audioOnly, ffmpegPath: ffmpegPath) == key else {
                throw TranscodeError.sourceChanged
            }
        }
        let reused = try await publisher.publish(staging: staging, output: output, manifest: manifestURL, key: key, bytes: bytes)
        return Result(outputURL: output, cached: reused, audioOnly: audioOnly)
    }
    /// Path/mode-sensitive fingerprint; sub-second edits invalidate a cached copy.
    public static func cacheKey(source: URL, audioOnly: Bool, ffmpegPath: String) throws -> String {
        let identity: String
        if source.isFileURL {
            let resolved = source.resolvingSymlinksInPath().standardizedFileURL
            let attributes = try FileManager.default.attributesOfItem(atPath: resolved.path)
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let date = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            identity = "\(resolved.path)\n\(size)\n\(date.bitPattern)\n\(inode)"
        } else { identity = source.absoluteString + "\n" + UUID().uuidString }
        let executable = try? FileManager.default.attributesOfItem(atPath: ffmpegPath)
        let versionDate = (executable?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return SHA256.hash(data: Data("flayer-av-compat-v3\n\(identity)\n\(audioOnly)\n\(ffmpegPath)\n\(versionDate)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
    /// Only User-Agent and Referer may reach ffmpeg's argv, which other local processes can read;
    /// any other request header (cookies, tokens) needs the mpv engine.
    static func requestHeaders(_ source: MediaSource) throws -> String {
        guard source.headers.keys.allSatisfy({ ["user-agent", "referer"].contains($0.lowercased()) }) else {
            throw TranscodeError.networkSourceRequiresMPV
        }
        var headers = source.headers
        if let value = source.userAgent, !value.isEmpty { headers["User-Agent"] = value }
        if let value = source.referer, !value.isEmpty { headers["Referer"] = value }
        let tokens = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        for (name, value) in headers {
            guard !name.isEmpty, name.unicodeScalars.allSatisfy(tokens.contains),
                  !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw TranscodeError.failed("invalid network header")
            }
        }
        return headers.keys.sorted().map { "\($0): \(headers[$0]!)\r\n" }.joined()
    }
    private static func fileBytes(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }
    private static func validCached(_ output: URL, _ manifest: URL, key: String) -> Bool {
        guard let data = try? Data(contentsOf: manifest), let saved = try? JSONDecoder().decode(Manifest.self, from: data),
              saved.key == key, saved.bytes > 0 else { return false }
        return fileBytes(output) == saved.bytes
    }
    private actor CachePublisher {
        func publish(staging: URL, output: URL, manifest: URL, key: String, bytes: Int64) throws -> Bool {
            try Task.checkCancellation()
            let fm = FileManager.default
            if validCached(output, manifest, key: key) { return true }
            if fm.fileExists(atPath: output.path) { try fm.removeItem(at: output) }
            try fm.moveItem(at: staging, to: output)
            do { try JSONEncoder().encode(Manifest(key: key, bytes: bytes)).write(to: manifest, options: .atomic) }
            catch { try? fm.removeItem(at: output); throw error }
            return false
        }
    }
    private static var defaultCacheDirectory: URL {
        FlayerStorageLocations.applicationSupport.appendingPathComponent("MediaCache", isDirectory: true)
    }
    public static func cacheSizeMB() -> Double {
        guard let files = FileManager.default.enumerator(at: defaultCacheDirectory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in files { total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return Double(total) / 1_048_576
    }
    public static func clearCache() { try? FileManager.default.removeItem(at: defaultCacheDirectory) }
}
