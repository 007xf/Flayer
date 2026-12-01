import CryptoKit
import Darwin
import Foundation

/// How long and how much the detail cache may keep. Files are judged by modification time; a cache hit on an image
/// refreshes it, so the oldest-modified file is also the least recently used one.
struct TitleDetailCachePolicy: Equatable, Sendable {
    let maxAge: TimeInterval
    let maxBytes: Int

    static let standard = TitleDetailCachePolicy(maxAge: 30 * 86_400, maxBytes: 150 * 1024 * 1024)
}

/// The only way the detail cache touches the disk when it prunes, so tests can drive it without real files.
struct TitleDetailCacheFiles: Sendable {
    struct Item: Equatable, Sendable {
        let url: URL
        let bytes: Int
        let modified: Date
    }

    var list: @Sendable (URL) -> [Item]
    var remove: @Sendable (URL) -> Void
    var touch: @Sendable (URL, Date) -> Void

    static let live = TitleDetailCacheFiles(
        list: { directory in
            let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
            let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
            return urls.compactMap { url in
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return nil }
                return Item(url: url, bytes: values.fileSize ?? 0, modified: values.contentModificationDate ?? .distantPast)
            }
        },
        remove: { try? FileManager.default.removeItem(at: $0) },
        touch: { try? FileManager.default.setAttributes([.modificationDate: $1], ofItemAtPath: $0.path) })
}

/// Only normalized provider data goes here. Local IDs, titles and paths stay in the library.
struct TitleDetailCache: Sendable {
    static let lifetime: TimeInterval = 7 * 86_400

    struct Entry<Value: Codable & Sendable>: Codable, Sendable {
        let value: Value
        let expiresAt: Date
    }

    let directory: URL
    let clears: ClearCounter
    var policy: TitleDetailCachePolicy = .standard
    var files: TitleDetailCacheFiles = .live
    var clock: @Sendable () -> Date = { Date() }

    func read<Value: Codable & Sendable>(_ type: Value.Type, key: String, generation: Int) -> Entry<Value>? {
        guard let data = clears.withGeneration(generation, {
            try? Data(contentsOf: file(key, extension: "json"))
        }) else { return nil }
        return try? JSONDecoder().decode(Entry<Value>.self, from: data)
    }

    func imageFile(key: String, generation: Int) -> URL? {
        clears.withGeneration(generation) {
            let hit = ["jpg", "png"].map { file(key, extension: $0) }.first { FileManager.default.fileExists(atPath: $0.path) }
            if let hit { files.touch(hit, clock()) }
            return hit
        }
    }

    @discardableResult
    func write(_ data: Data, key: String, extension suffix: String, generation: Int) -> URL? {
        clears.withGeneration(generation) {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let url = file(key, extension: suffix)
                try Self.writePrivate(data, to: url)
                prune(keeping: url)
                return url
            } catch {
                return nil
            }
        }
    }

    /// Writes `data` atomically with mode 0600 so cache files are owner-readable only (priv:N3).
    private static func writePrivate(_ data: Data, to destination: URL) throws {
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

    /// Drops files older than the policy's age, then the oldest ones until the folder fits the byte cap. Only files this
    /// cache names (a SHA-256 digest plus json/jpg/png) directly inside its own folder are ever listed or removed.
    /// `keeping` is the file just written; it survives even when it alone is over the cap.
    @discardableResult
    func prune(keeping kept: URL? = nil) -> Int {
        let folder = directory.standardizedFileURL.path
        let items = files.list(directory).filter { item in
            item.url.deletingLastPathComponent().standardizedFileURL.path == folder && Self.isCacheFileName(item.url.lastPathComponent)
        }
        let cutoff = clock().addingTimeInterval(-policy.maxAge)
        var removed = 0
        var survivors: [TitleDetailCacheFiles.Item] = []
        for item in items {
            if item.modified < cutoff && item.url != kept {
                files.remove(item.url)
                removed += 1
            } else {
                survivors.append(item)
            }
        }
        var total = survivors.reduce(0) { $0 + max(0, $1.bytes) }
        for item in survivors.sorted(by: { ($0.modified, $0.url.lastPathComponent) < ($1.modified, $1.url.lastPathComponent) }) {
            guard total > policy.maxBytes else { break }
            if item.url == kept { continue }
            files.remove(item.url)
            total -= max(0, item.bytes)
            removed += 1
        }
        return removed
    }

    /// Runs the prune under the clear lock so it cannot race a clear.
    func prune(generation: Int) {
        _ = clears.withGeneration(generation) { prune(keeping: nil) }
    }

    private static func isCacheFileName(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, ["json", "jpg", "png"].contains(String(parts[1])), parts[0].count == 64 else { return false }
        return parts[0].allSatisfy { $0.isASCII && ($0.isNumber || ("a"..."f").contains($0)) }
    }

    private func file(_ key: String, extension suffix: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + "." + suffix)
    }
}
