import Darwin
import Foundation

/// All implicit filesystem access is read-only. Walk from a user-selected directory, not by opening an
/// untrusted child path after a separate check. Media payloads are never opened while listing.
enum CatalogDisk {
    static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    static func components(_ url: URL) -> [String]? {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              url.path.hasPrefix("/"), !url.path.utf8.contains(0) else { return nil }
        let parts = url.noFollowPathComponents
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") }) else { return nil }
        return parts
    }

    private static let packageExtensions: Set<String> = [
        "app", "bundle", "framework", "plugin", "kext", "photoslibrary", "photolibrary", "pkg", "rtfd"
    ]
    static func mayDescend(_ name: String) -> Bool {
        !name.hasPrefix(".") && !packageExtensions.contains((name as NSString).pathExtension.lowercased())
    }
    static func isVideo(_ url: URL) -> Bool {
        PlaylistStore.isMediaFile(url) && !PlaylistStore.isAudioFile(url) && !PlaylistCodec.isPlaylistFile(url)
    }
    /// Purely lexical, also usable for the source of a completed rename/trash after it no longer exists.
    static func wouldListVideo(_ url: URL, root: URL, recursive: Bool) -> Bool {
        guard let names = relative(url, to: root), let leaf = names.last, !leaf.hasPrefix("."),
              recursive || names.count == 1, names.dropLast().allSatisfy(mayDescend) else { return false }
        return isVideo(url)
    }

    static func openDirectory(_ parts: [String]) -> Int32? {
        var parent = Darwin.open("/", directoryFlags)
        guard parent >= 0 else { return nil }
        for name in parts {
            let child = openat(parent, name, directoryFlags)
            close(parent)
            guard child >= 0 else { return nil }
            parent = child
        }
        return parent
    }

    static func isDirectory(_ url: URL) -> Bool {
        guard let parts = components(url), !parts.isEmpty, let d = openDirectory(parts) else { return false }
        close(d); return true
    }

    static func relative(_ candidate: URL, to root: URL) -> [String]? {
        guard let path = components(candidate), let base = components(root), !base.isEmpty,
              path.count > base.count, path.starts(with: base) else { return nil }
        return Array(path.dropFirst(base.count))
    }

    /// Stat and read the same confined regular file; no symlink target, FIFO, socket, directory or
    /// unbounded read. Reject races involving replacement, growth or mutation while reading.
    private static func withRegular<T>(_ candidate: URL, root: URL, _ body: (Int32, String, stat) -> T?) -> T? {
        guard let suffix = relative(candidate, to: root), let last = suffix.last,
              let base = components(root), let d = openDirectory(base + suffix.dropLast()) else { return nil }
        defer { close(d) }
        var initial = stat()
        guard fstatat(d, last, &initial, AT_SYMLINK_NOFOLLOW) == 0, (initial.st_mode & S_IFMT) == S_IFREG else { return nil }
        return body(d, last, initial)
    }

    static func isRegular(_ file: URL, root: URL) -> Bool { withRegular(file, root: root) { _, _, _ in true } ?? false }

    /// Per-visible-card session. Keep each in-root directory descriptor (or absence) for the
    /// duration of the read only: a film with 35 poster names does not re-open the mount 35 times.
    final class Sidecars {
        private let root: URL
        private var opened: [[String]: Int32] = [:]
        private var absent = Set<[String]>()
        init?(root: URL) {
            guard let p = components(root), !p.isEmpty, let fd = openDirectory(p) else { return nil }
            self.root = root; opened[[]] = fd
        }
        deinit { for d in opened.values { close(d) } }
        private func directory(_ path: [String]) -> Int32? {
            if let d = opened[path] { return d }
            guard !absent.contains(path), let name = path.last, let parent = directory(Array(path.dropLast())) else { return nil }
            let fd = openat(parent, name, directoryFlags)
            guard fd >= 0 else { absent.insert(path); return nil }
            opened[path] = fd; return fd
        }
        /// Scope-confined cache stamp for previously normalized, disk-cached posters. Seconds-only
        /// mtime/size collide when a user replaces one same-size poster twice in a second.
        func directoryStamp(_ folder: URL) -> String? {
            guard let p = components(folder), let r = components(root), p.starts(with:r),
                  let d = directory(Array(p.dropFirst(r.count))) else { return nil }
            var info = stat()
            guard fstat(d,&info) == 0 else { return nil }
            return "\(info.st_dev):\(info.st_ino):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
        }
        func stamp(_ file: URL) -> String? {
            guard let path = relative(file, to: root), let name = path.last, let d = directory(Array(path.dropLast())) else { return nil }
            var s = stat()
            guard fstatat(d,name,&s,AT_SYMLINK_NOFOLLOW) == 0, (s.st_mode & S_IFMT) == S_IFREG,
                  s.st_size > 0, s.st_size <= ArtworkImageNormalizer.maximumInputBytes else { return nil }
            return "sc|v2-\(s.st_dev)-\(s.st_ino)-\(s.st_size)-\(s.st_mtimespec.tv_sec)-\(s.st_mtimespec.tv_nsec)-\(s.st_ctimespec.tv_sec)-\(s.st_ctimespec.tv_nsec)|\(name)"
        }
        enum Presence { case missing, regular, unusable }
        func presence(_ file: URL) -> Presence {
            guard let path = relative(file, to: root), let name = path.last, let d = directory(Array(path.dropLast())) else { return .missing }
            var info = stat()
            guard fstatat(d, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT ? .missing : .unusable }
            return (info.st_mode & S_IFMT) == S_IFREG ? .regular : .unusable
        }
        /// Snapshot names only; no mounting, recursion or media reads. A large, unreadable or changing
        /// directory cannot provide affirmative ownership evidence. Reopening "." gives an independent offset.
        func members(of folder: URL) -> (videos: [String], folders: [String])? {
            guard let all = components(folder), let base = components(root), all.starts(with: base),
                  let d = directory(Array(all.dropFirst(base.count))) else { return nil }
            let fresh = openat(d, ".", directoryFlags)
            guard fresh >= 0 else { return nil }
            guard let list = fdopendir(fresh) else { close(fresh); return nil }
            defer { closedir(list) }
            var before = stat()
            guard fstat(d, &before) == 0 else { return nil }
            var count = 0, videos: [String] = [], folders: [String] = []
            while true {
                if Task.isCancelled { return nil }
                errno = 0
                guard let raw = readdir(list) else {
                    var after = stat()
                    guard errno == 0, fstat(d, &after) == 0,
                          after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
                          after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else { return nil }
                    return (videos, folders)
                }
                let n = Int(raw.pointee.d_namlen)
                guard let name = withUnsafeBytes(of: &raw.pointee.d_name, { String(bytes: $0.prefix(n), encoding: .utf8) }) else { return nil }
                guard name != ".", name != ".." else { continue }
                count += 1
                guard count <= 256 else { return nil }
                if name.hasPrefix(".") { continue }
                let item = folder.appendingPathComponent(name)
                let potentialVideo = PlaylistStore.isMediaFile(item) && !PlaylistStore.isAudioFile(item) && !PlaylistCodec.isPlaylistFile(item)
                let type = Int32(raw.pointee.d_type)
                if type == DT_DIR { folders.append(name); continue }
                if type == DT_REG { if potentialVideo { videos.append(name) }; continue }
                if type != DT_UNKNOWN && !potentialVideo { continue }
                var info = stat()
                guard fstatat(d, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
                switch info.st_mode & S_IFMT {
                case S_IFDIR: folders.append(name)
                case S_IFREG: if potentialVideo { videos.append(name) }
                default: if potentialVideo { return nil }
                }
            }
        }

        func read(_ file: URL, limit: Int) -> Data? {
            guard let path = relative(file, to: root), let name = path.last,
                  let d = directory(Array(path.dropLast())) else { return nil }
            var initial = stat()
            guard fstatat(d, name, &initial, AT_SYMLINK_NOFOLLOW) == 0,
                  (initial.st_mode & S_IFMT) == S_IFREG, initial.st_size > 0, initial.st_size <= limit else { return nil }
            let fd = openat(d, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            func unchanged() -> Bool {
                var now = stat()
                return fstat(fd, &now) == 0 && (now.st_mode & S_IFMT) == S_IFREG &&
                    now.st_dev == initial.st_dev && now.st_ino == initial.st_ino && now.st_size == initial.st_size &&
                    now.st_mtimespec.tv_sec == initial.st_mtimespec.tv_sec && now.st_mtimespec.tv_nsec == initial.st_mtimespec.tv_nsec
            }
            guard unchanged(), let data = try? handle.read(upToCount: limit + 1),
                  data.count == initial.st_size, unchanged() else { return nil }
            return data
        }
    }
}

/// Pull-driven enumeration: at most 128 results/512 directory entries per turn. Bounded memory
/// independent of the library size; the complete staged snapshot is committed only after EOF.
actor CatalogWalk {
    struct Entry: Sendable {
        let url: URL
        let bytes: Int64
        let modified: Double
    }
    private final class OpenFolder {
        let directory: UnsafeMutablePointer<DIR>
        let url: URL
        init?(_ fd: Int32, url: URL) {
            guard let d = fdopendir(fd) else { close(fd); return nil }
            self.directory = d; self.url = url
        }
        deinit { closedir(directory) }
    }
    private var frames: [OpenFolder] = []
    private let root: URL
    private let recursive: Bool
    private var started = false
    private var rootDevice: dev_t = 0
    private var rootInode: ino_t = 0
    init(root: URL, recursive: Bool) { self.root = root; self.recursive = recursive }

    func next() throws -> [Entry]? {
        try Task.checkCancellation()
        if !started {
            guard let parts = CatalogDisk.components(root), !parts.isEmpty, let fd = CatalogDisk.openDirectory(parts),
                  let node = OpenFolder(fd, url: root) else { throw LibraryCatalogError.rootUnavailable }
            var info = stat()
            guard fstat(dirfd(node.directory), &info) == 0 else { throw LibraryCatalogError.rootUnavailable }
            rootDevice = info.st_dev; rootInode = info.st_ino
            frames.append(node); started = true
        }
        var batch: [Entry] = []
        for _ in 0..<512 {
            try Task.checkCancellation()
            guard let node = frames.last else {
                guard let parts = CatalogDisk.components(root), let fd = CatalogDisk.openDirectory(parts) else {
                    throw LibraryCatalogError.rootUnavailable
                }
                defer { close(fd) }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_dev == rootDevice, info.st_ino == rootInode else {
                    throw LibraryCatalogError.rootUnavailable
                }
                return batch.isEmpty ? nil : batch
            }
            errno = 0
            guard let raw = readdir(node.directory) else {
                guard errno == 0 else { throw LibraryCatalogError.scanIncomplete }
                frames.removeLast(); continue
            }
            let count = Int(raw.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: &raw.pointee.d_name, { String(bytes: $0.prefix(count), encoding: .utf8) }),
                  !name.isEmpty, !name.hasPrefix(".") else { continue }
            let parent = dirfd(node.directory)
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }; throw LibraryCatalogError.scanIncomplete
            }
            let type = info.st_mode & S_IFMT
            if type == S_IFDIR {
                guard recursive else { continue }
                let url = node.url.appendingPathComponent(name, isDirectory: true)
                guard CatalogDisk.mayDescend(name) else { continue }
                guard frames.count < 128 else { throw LibraryCatalogError.scanIncomplete }
                let fd = openat(parent, name, CatalogDisk.directoryFlags)
                if fd < 0 {
                    if errno == ENOENT || errno == ELOOP || errno == ENOTDIR { continue }
                    throw LibraryCatalogError.scanIncomplete
                }
                guard let child = OpenFolder(fd, url: url) else { throw LibraryCatalogError.scanIncomplete }
                frames.append(child); continue
            }
            guard type == S_IFREG else { continue }
            let url = node.url.appendingPathComponent(name, isDirectory: false)
            guard CatalogDisk.isVideo(url) else { continue }
            let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
            batch.append(Entry(url: url, bytes: info.st_size, modified: modified))
            if batch.count == 128 { break }
        }
        return batch
    }
}
