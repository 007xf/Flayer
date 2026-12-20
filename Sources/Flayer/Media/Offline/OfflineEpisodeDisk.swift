import CryptoKit
import Darwin
import Foundation

struct OfflineFileStamp: Codable, Equatable, Sendable {
    let bytes: Int64, inode: UInt64, device: Int32
    let modified: Int, modifiedNanos: Int, changed: Int, changedNanos: Int
    init(_ s: stat) {
        bytes = s.st_size; inode = s.st_ino; device = s.st_dev
        modified = s.st_mtimespec.tv_sec; modifiedNanos = s.st_mtimespec.tv_nsec
        changed = s.st_ctimespec.tv_sec; changedNanos = s.st_ctimespec.tv_nsec
    }
}
struct OfflineStoredPart: Codable, Sendable {
    let ext: String, hash: String, stamp: OfflineFileStamp
}
struct OfflineStoredEpisode: Codable, Sendable {
    let identity: OfflineEpisodeIdentity, directory: UUID, version: String
    let media: OfflineStoredPart, caption: OfflineStoredPart?
    var pinned: Bool, touched: Date
    var displayTitle: String? = nil
    var bytes: Int { Int(media.stamp.bytes + (caption?.stamp.bytes ?? 0)) }
}
struct OfflineEpisodeCatalog: Codable {
    var schema = 1
    var policies: [String: OfflineEpisodePolicy] = [:]
    var episodes: [String: OfflineStoredEpisode] = [:]
    var policyDisplayTitles: [String: String]? = nil
    /// Retirements still awaiting confirmed removal. Missing in previous stores.
    var retiring: [OfflineStoredEpisode]? = nil
}
/// All content is private to a dedicated directory. One process holds this directory's exclusive lock
/// for its lifetime. Never adopt an existing unlabeled directory or recursively delete anything.
final class OfflineEpisodeDisk: @unchecked Sendable {
    /// Filesystem boundaries captured by the store, not mutable process-wide state.
    struct IO: Sendable {
        let trash: @Sendable (URL) throws -> Void
        var volumeFree: (@Sendable () throws -> Int)?
        var beforeRetire: (@Sendable (URL) -> Void)?
    }
    @TaskLocal static var injectedIO: IO? = nil
    private let io = OfflineEpisodeDisk.injectedIO
    let root: URL, owner: String, descriptor: Int32
    let rootID: UInt64, rootDevice: Int32
    private var needsReopen = false
    static let storeFolder = "FlayerOfflineEpisodes-v1"
    private var pendingRetirements: [OfflineStoredEpisode] = []
    private let fm = FileManager.default
    private static let failure = OfflineEpisodeError.storeUnavailable
    init(parent: URL) throws {
        guard parent.isFileURL else { throw Self.failure }
        // The caller owns/creates its existing application-support parent.
        root = parent.resolvingSymlinksInPath().appendingPathComponent(Self.storeFolder, isDirectory: true)
        let created = mkdir(root.path, 0o700) == 0
        guard created || errno == EEXIST else { throw Self.failure }
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.failure }
        var success = false
        defer { if !success { _ = Darwin.close(fd) } }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw OfflineEpisodeError.busy }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_uid == geteuid(), s.st_mode & 0o077 == 0 else { throw Self.failure }
        let marker = root.appendingPathComponent(".offline-owner")
        if created {
            let value = UUID().uuidString
            try Self.writeNew(Data(value.utf8), marker)
            try Self.writeNew(try JSONEncoder().encode(OfflineEpisodeCatalog()), root.appendingPathComponent("catalog-v1.json"))
            guard fsync(fd) == 0 else { throw Self.failure }
            owner = value
        } else {
            owner = try Self.readOwner(in: fd)
        }
        descriptor = fd; rootID = s.st_ino; rootDevice = s.st_dev; success = true
    }
    deinit { _ = Darwin.close(descriptor) }
    func checkRoot() throws {
        var s = stat()
        guard !needsReopen, lstat(root.path, &s) == 0, s.st_ino == rootID, s.st_dev == rootDevice,
              s.st_mode & S_IFMT == S_IFDIR else { throw Self.failure }
    }
    static func regular(_ url: URL, managed: Bool = true) throws -> FileHandle {
        try regular(url.path, beside: AT_FDCWD, managed: managed)
    }
    private static func regular(_ path: String, beside directory: Int32, managed: Bool) throws -> FileHandle {
        let fd = openat(directory, path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Self.failure }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG,
              !managed || (s.st_nlink == 1 && s.st_uid == geteuid()) else {
            _ = Darwin.close(fd); throw Self.failure
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    static func stamp(_ f: FileHandle) throws -> OfflineFileStamp {
        var s = stat(); guard fstat(f.fileDescriptor, &s) == 0 else { throw failure }
        return OfflineFileStamp(s)
    }
    static func smallFile(_ u: URL, limit: Int) throws -> Data {
        try smallFile(u.path, beside: AT_FDCWD, limit: limit)
    }
    private static func smallFile(_ path: String, beside directory: Int32, limit: Int) throws -> Data {
        let f = try regular(path, beside: directory, managed: true); defer { try? f.close() }
        guard try stamp(f).bytes <= limit else { throw failure }
        let data = try f.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw failure }; return data
    }
    static func writeNew(_ data: Data, _ u: URL) throws {
        let fd = open(u.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure }
        let f = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? f.close() }
        try f.write(contentsOf: data); try f.synchronize()
    }
    private static func readOwner(in directory: Int32) throws -> String {
        let value = try smallFile(".offline-owner", beside: directory, limit: 36)
        guard value.count == 36, let text = String(data: value, encoding: .utf8), UUID(uuidString: text) != nil else { throw failure }
        return text
    }

    /// History clearing can precede the first session or overlap the store's exclusive writer.
    /// Read the atomically replaced index only: no directory creation, reconciliation, locks or asset I/O.
    static func storedIdentities(beside database: URL) throws -> [OfflineEpisodeIdentity] {
        let root = database.deletingLastPathComponent().appendingPathComponent(storeFolder, isDirectory: true)
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return [] }
            throw failure
        }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw failure }
        _ = try readOwner(in: fd)
        return try catalog(in: fd).episodes.values.map(\.identity)
    }

    func load() throws -> OfflineEpisodeCatalog {
        try checkRoot()
        return try Self.catalog(in: descriptor)
    }
    private static func catalog(in directory: Int32) throws -> OfflineEpisodeCatalog {
        let data = try smallFile("catalog-v1.json", beside: directory, limit: 8 * 1_048_576)
        guard var c = try? JSONDecoder().decode(OfflineEpisodeCatalog.self, from: data), c.schema == 1,
              c.policies.count <= OfflineEpisodeLimits.entries, c.episodes.count <= OfflineEpisodeLimits.entries,
              c.policies.allSatisfy({ $0.key.count == 64 && $0.value.valid }),
              c.episodes.allSatisfy({ k, r in
                k == Self.key(r.identity) && r.identity.mediaID > 0 && r.identity.source.count == 64 && r.identity.locator.count == 64 &&
                r.version.count == 64 && Self.valid(r.media, extensions: OfflinePersonalFileSource.mediaExtensions) &&
                (r.caption.map { Self.valid($0, extensions: OfflinePersonalFileSource.captionExtensions) &&
                    $0.stamp.bytes <= OfflineEpisodeLimits.captionMax } ?? true)
              }), Set(c.episodes.values.map(\.directory)).count == c.episodes.count else { throw Self.failure }
        if let retiring = c.retiring {
            let live = Set(c.episodes.values.map(\.directory))
            guard retiring.count <= OfflineEpisodeLimits.entries,
                  Set(retiring.map(\.directory)).count == retiring.count,
                  retiring.allSatisfy({ r in
                    !r.pinned && !live.contains(r.directory) &&
                    Self.valid(r.media, extensions: OfflinePersonalFileSource.mediaExtensions) &&
                    (r.caption.map { Self.valid($0, extensions: OfflinePersonalFileSource.captionExtensions) &&
                        $0.stamp.bytes <= OfflineEpisodeLimits.captionMax } ?? true)
                  }) else { throw Self.failure }
        }
        // Optional labels are never authority. Drop stale or unsafe labels, not playable media.
        if let titles = c.policyDisplayTitles {
            c.policyDisplayTitles = titles.filter { c.policies[$0.key] != nil }.compactMapValues { offlineDisplayTitle($0) }
        }
        for (id, item) in c.episodes where item.displayTitle != nil {
            let label = offlineDisplayTitle(item.displayTitle)
            if label != item.displayTitle { c.episodes[id]?.displayTitle = label }
        }
        return c
    }
    private static func valid(_ p: OfflineStoredPart, extensions: Set<String>) -> Bool {
        extensions.contains(p.ext) && p.hash.count == 64 && p.stamp.bytes > 0 && p.stamp.bytes <= OfflineEpisodeLimits.maximum
    }
    static func key(_ id: OfflineEpisodeIdentity) -> String { id.source + "." + String(id.mediaID) + "." + id.locator }
    /// Inaccessibility, an unrecognised owner and a symlink are not proof of removal.
    func isAbsent(_ directory: URL) -> Bool {
        var s = stat()
        return (try? checkRoot()) != nil && lstat(directory.path, &s) != 0 && errno == ENOENT
    }

    func save(_ catalog: OfflineEpisodeCatalog, retiring: [OfflineStoredEpisode] = []) throws {
        try checkRoot()
        // Carry unresolved retirements through unrelated policy, lease and download commits.
        let journal = pendingRetirements.filter { !isAbsent(directory($0.directory, temporary: false)) } + retiring
        guard journal.count <= OfflineEpisodeLimits.entries else { throw Self.failure }
        var c = catalog
        c.retiring = journal.isEmpty ? nil : journal
        let dest = root.appendingPathComponent("catalog-v1.json"), temp = root.appendingPathComponent(".catalog-next-" + owner)
        let before = try Self.regular(dest); try before.close()
        // Fixed, store-owned staging name. Never unlink a link or an unrelated file on failure.
        if fm.fileExists(atPath: temp.path) {
            let old = try Self.regular(temp); try old.close(); guard unlink(temp.path) == 0 else { throw Self.failure }
        }
        let bytes = try JSONEncoder().encode(c)
        guard bytes.count <= 8 * 1_048_576 else { throw Self.failure }
        try Self.writeNew(bytes, temp)
        guard rename(temp.path, dest.path) == 0 else { throw Self.failure }
        // A failed directory sync after rename has an indeterminate on-disk outcome. Freeze this
        // instance (including orphan cleanup); reopen reconciles whichever catalog survived.
        guard fsync(descriptor) == 0 else { needsReopen = true; throw Self.failure }
        pendingRetirements = journal
    }
    func directory(_ id: UUID, temporary: Bool) -> URL {
        root.appendingPathComponent((temporary ? "stage-" : "asset-") + id.uuidString, isDirectory: true)
    }
    func start(_ id: UUID) throws -> URL {
        try checkRoot()
        let d = directory(id, temporary: true); guard mkdir(d.path, 0o700) == 0 else { throw Self.failure }
        try Self.writeNew(Data(owner.utf8), d.appendingPathComponent(".owner")); return d
    }
    func owns(_ d: URL) -> Bool {
        var s = stat()
        return (try? checkRoot()) != nil && lstat(d.path, &s) == 0 && s.st_mode & S_IFMT == S_IFDIR &&
            s.st_uid == geteuid() && s.st_mode & 0o077 == 0 &&
            (try? Self.smallFile(d.appendingPathComponent(".owner"), limit: 36)) == Data(owner.utf8)
    }
    func publish(_ id: UUID) throws {
        let d = directory(id, temporary: true), target = directory(id, temporary: false)
        guard owns(d) else { throw Self.failure }
        let fd = open(d.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Self.failure }; defer { _ = Darwin.close(fd) }
        guard fsync(fd) == 0, renamex_np(d.path, target.path, UInt32(RENAME_EXCL)) == 0,
              fsync(descriptor) == 0 else { throw Self.failure }
    }
    func volumeFree() throws -> Int {
        try checkRoot()
        if let measure = io?.volumeFree { return try measure() }
        var s = statfs(); guard fstatfs(descriptor, &s) == 0 else { throw Self.failure }
        let (n, overflow) = UInt64(s.f_bavail).multipliedReportingOverflow(by: UInt64(s.f_bsize))
        return overflow || n > UInt64(Int.max) ? Int.max : Int(n)
    }
    /// Only regular files owned by this account qualify as disposable Finder metadata.
    private func finderMetadata(_ name: String, in d: URL) -> Bool {
        guard name == ".DS_Store" || name.hasPrefix("._"),
              let file = try? Self.regular(d.appendingPathComponent(name)) else { return false }
        try? file.close()
        return true
    }
    func removable(_ d: URL, matching episode: OfflineStoredEpisode? = nil) -> [String]? {
        guard owns(d), let entries = try? fm.contentsOfDirectory(atPath: d.path) else { return nil }
        let files = entries.filter { !finderMetadata($0, in: d) }
        if let episode {
            // A supported extension alone does not make an extra file part of this episode.
            var expected: Set<String> = [".owner", "media." + episode.media.ext]
            if let caption = episode.caption { expected.insert("caption." + caption.ext) }
            guard d == directory(episode.directory, temporary: false), Set(files) == expected,
                  validFiles(episode) else { return nil }
            return entries
        }
        // A private partial stage has no catalog record, but never two media files or two captions.
        let allowed = Set([".owner"] + OfflinePersonalFileSource.mediaExtensions.map { "media." + $0 } +
            OfflinePersonalFileSource.captionExtensions.map { "caption." + $0 })
        guard Set(files).isSubset(of: allowed),
              files.filter({ $0.hasPrefix("media.") }).count <= 1,
              files.filter({ $0.hasPrefix("caption.") }).count <= 1 else { return nil }
        for name in files {
            guard let f = try? Self.regular(d.appendingPathComponent(name)) else { return nil }
            try? f.close()
        }
        return entries
    }

    /// Move the entire residual folder. A failed injected operation must never fall
    /// through to system Trash. Already-retained folders keep their name on failure.
    private func preserve(_ d: URL) {
        guard d.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
              owns(d) else { return }
        do {
            if let io { try io.trash(d) }
            else { try fm.trashItem(at: d, resultingItemURL: nil) }
        } catch {
            guard !d.lastPathComponent.hasPrefix("retained-"), owns(d) else { return }
            let target = root.appendingPathComponent("retained-" + UUID().uuidString, isDirectory: true)
            _ = renamex_np(d.path, target.path, UInt32(RENAME_EXCL))
        }
    }

    /// Discard only matching stamped parts. Finder files travel with any unrecognised
    /// contents to the Trash or retained folder; remove them only for a clean rmdir.
    func cleanup(_ d: URL, matching episode: OfflineStoredEpisode? = nil) {
        if episode != nil { io?.beforeRetire?(d) }
        guard owns(d) else { return }
        if let episode {
            guard d == directory(episode.directory, temporary: false) else { return }
            func discard(_ part: OfflineStoredPart, _ prefix: String) {
                let file = d.appendingPathComponent(prefix + "." + part.ext)
                if matches(file, part) { _ = unlink(file.path) }
            }
            discard(episode.media, "media")
            if let caption = episode.caption { discard(caption, "caption") }
        } else {
            // Unknown partial-stage contents are not a license to delete or move them.
            guard let entries = removable(d) else { return }
            for name in entries where name != ".owner" && !finderMetadata(name, in: d) {
                _ = unlink(d.appendingPathComponent(name).path)
            }
        }
        guard owns(d), let remaining = try? fm.contentsOfDirectory(atPath: d.path),
              remaining.allSatisfy({ $0 == ".owner" || finderMetadata($0, in: d) }) else { preserve(d); return }
        for name in remaining where name != ".owner" {
            guard finderMetadata(name, in: d), unlink(d.appendingPathComponent(name).path) == 0 else { preserve(d); return }
        }
        guard owns(d), (try? fm.contentsOfDirectory(atPath: d.path)) == [".owner"] else { preserve(d); return }
        let marker = d.appendingPathComponent(".owner")
        guard unlink(marker.path) == 0 else { preserve(d); return }
        if rmdir(d.path) != 0 {
            // A new entry may have arrived between the list and rmdir. Do not recurse.
            try? Self.writeNew(Data(owner.utf8), marker)
            preserve(d)
        }
    }
    func reconcile(_ c: inout OfflineEpisodeCatalog) throws {
        try checkRoot()
        // Only forget an unpinned bundle if the directory itself is positively absent.
        let absent = c.episodes.filter { _, entry in
            !entry.pinned && isAbsent(directory(entry.directory, temporary: false))
        }.map(\.key)
        for k in absent { c.episodes.removeValue(forKey: k) }
        let keep = Set(c.episodes.values.map { directory($0.directory, temporary: false).lastPathComponent })
        let retiring = c.retiring ?? []
        c.retiring = nil
        pendingRetirements = retiring
        for name in try fm.contentsOfDirectory(atPath: root.path) where !keep.contains(name) {
            guard let p = name.firstIndex(of: "-"),
                  let id = UUID(uuidString: String(name[name.index(after: p)...])) else { continue }
            if name == "retained-" + id.uuidString {
                preserve(root.appendingPathComponent(name, isDirectory: true))
                continue
            }
            let d = directory(id, temporary: name.hasPrefix("stage-"))
            guard d.lastPathComponent == name, owns(d) else { continue }
            if name.hasPrefix("stage-") {
                if removable(d) == nil { preserve(d) } else { cleanup(d) }
            } else if let entry = retiring.first(where: { $0.directory == id }) { cleanup(d, matching: entry) }
            else { preserve(d) } // Legacy orphan: there is no stamp authorizing deletion.
        }
        if !absent.isEmpty || !retiring.isEmpty { try save(c) }
    }
    private func matches(_ file: URL, _ part: OfflineStoredPart) -> Bool {
        guard let f = try? Self.regular(file) else { return false }
        defer { try? f.close() }; return (try? Self.stamp(f)) == part.stamp
    }
    func validFiles(_ e: OfflineStoredEpisode) -> Bool {
        let dir = directory(e.directory, temporary: false)
        return owns(dir) && matches(dir.appendingPathComponent("media." + e.media.ext), e.media) &&
            (e.caption.map { matches(dir.appendingPathComponent("caption." + $0.ext), $0) } ?? true)
    }
    static func mediaPart(_ u: URL, digest: String) throws -> OfflineStoredPart {
        let f = try regular(u); defer { try? f.close() }
        let prefix = Array((try f.read(upToCount: 32)) ?? Data()), ext = u.pathExtension
        let iso = prefix.count >= 12 && (String(bytes: prefix[4..<8], encoding: .ascii) == "ftyp" ||
            (ext == "mov" && ["moov", "mdat", "wide"].contains(String(bytes: prefix[4..<8], encoding: .ascii) ?? "")))
        let ebml = prefix.starts(with: [0x1a, 0x45, 0xdf, 0xa3])
        guard ["mkv", "webm"].contains(ext) ? ebml : iso else { throw OfflineEpisodeError.unsupported }
        return .init(ext: ext, hash: digest, stamp: try stamp(f))
    }
    /// A selected local text caption or its unique, same-folder episode match.
    static func selectedCaption(_ url: URL) throws -> (data: Data, ext: String, hash: String) {
        guard url.isFileURL, OfflinePersonalFileSource.captionExtensions.contains(url.pathExtension.lowercased()) else {
            throw OfflineEpisodeError.captionInvalid
        }
        do {
            let f = try regular(url, managed: false); defer { try? f.close() }
            let before = try stamp(f)
            guard before.bytes > 0, before.bytes <= OfflineEpisodeLimits.captionMax else { throw OfflineEpisodeError.captionInvalid }
            let data = try f.read(upToCount: OfflineEpisodeLimits.captionMax + 1) ?? Data()
            guard data.count == before.bytes, try stamp(f) == before, !data.contains(0),
                  let txt = String(data: data, encoding: .utf8), let format = SubtitleFormat(fileExtension: url.pathExtension),
                  !SubtitleParser.parse(text: txt, format: format).cues.isEmpty else { throw OfflineEpisodeError.captionInvalid }
            return (data, url.pathExtension.lowercased(), SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        } catch { throw OfflineEpisodeError.captionInvalid }
    }
}
