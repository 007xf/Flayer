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
    var beforeRename: (@Sendable () -> Void)? = nil

    func read<Value: Codable & Sendable>(_ type: Value.Type, key: String, generation: Int) -> Entry<Value>? {
        guard clears.value == generation else { return nil }
        guard let data = try? Data(contentsOf: file(key, extension: "json")),
              clears.value == generation else { return nil }
        return try? JSONDecoder().decode(Entry<Value>.self, from: data)
    }

    func imageFile(key: String, generation: Int) -> URL? {
        guard clears.value == generation else { return nil }
        guard let hit = ["jpg", "png"].map({ file(key, extension: $0) }).first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              clears.value == generation else { return nil }
        files.touch(hit, clock())
        guard clears.value == generation else { return nil }
        return hit
    }

    /// Writes the new file beside `directory` before taking `ClearCounter`, so multi-megabyte disk
    /// writes never block main-actor generation reads. The lock covers only the generation check
    /// paired with creating `directory` (when absent) and a single `rename`, then each prune removal.
    @discardableResult
    func write(_ data: Data, key: String, extension suffix: String, generation: Int) -> URL? {
        guard clears.value == generation else { return nil }
        let destination = file(key, extension: suffix)
        let parent = directory.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let pending = parent.appendingPathComponent(".\(directory.lastPathComponent).\(destination.lastPathComponent).tmp-\(UUID().uuidString)")
        do {
            try Self.writePrivateTemp(data, to: pending)
        } catch {
            return nil
        }
        beforeRename?()
        let renamed: URL? = clears.withGeneration(generation) {
            var status = stat()
            if stat(directory.path, &status) != 0 {
                let mk = directory.path.withCString { Darwin.mkdir($0, mode_t(0o700)) }
                if mk != 0 && errno != EEXIST { return nil }
                _ = directory.path.withCString { Darwin.chmod($0, mode_t(0o700)) }
            }
            let rc = pending.path.withCString { src in
                destination.path.withCString { dst in Darwin.rename(src, dst) }
            }
            return rc == 0 ? destination : nil
        }
        guard let url = renamed else {
            try? FileManager.default.removeItem(at: pending)
            return nil
        }
        _ = prune(keeping: url, generation: generation)
        return url
    }

    /// Writes `data` to a new private staging file with mode 0600 outside `ClearCounter` (priv:N3).
    private static func writePrivateTemp(_ data: Data, to pending: URL) throws {
        let fd = pending.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)) }
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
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
        prune(keeping: kept, generation: nil)
    }

    /// Lists the folder outside `ClearCounter` and checks the generation around each individual removal.
    func prune(generation: Int) {
        _ = prune(keeping: nil, generation: generation)
    }

    @discardableResult
    private func prune(keeping kept: URL?, generation: Int?) -> Int {
        if let generation, clears.value != generation { return 0 }
        let folder = directory.standardizedFileURL.path
        let items = files.list(directory).filter { item in
            item.url.deletingLastPathComponent().standardizedFileURL.path == folder && Self.isCacheFileName(item.url.lastPathComponent)
        }
        func removeOne(_ url: URL) -> Bool {
            if let generation {
                return clears.withGeneration(generation) {
                    files.remove(url)
                    return true
                } ?? false
            }
            files.remove(url)
            return true
        }
        let cutoff = clock().addingTimeInterval(-policy.maxAge)
        var removed = 0
        var survivors: [TitleDetailCacheFiles.Item] = []
        for item in items {
            if item.modified < cutoff && item.url != kept {
                guard removeOne(item.url) else { return removed }
                removed += 1
            } else {
                survivors.append(item)
            }
        }
        var total = survivors.reduce(0) { $0 + max(0, $1.bytes) }
        for item in survivors.sorted(by: { ($0.modified, $0.url.lastPathComponent) < ($1.modified, $1.url.lastPathComponent) }) {
            guard total > policy.maxBytes else { break }
            if item.url == kept { continue }
            guard removeOne(item.url) else { return removed }
            total -= max(0, item.bytes)
            removed += 1
        }
        return removed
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
