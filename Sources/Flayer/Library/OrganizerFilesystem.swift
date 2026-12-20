import Darwin
import Foundation

/// The organizer accepts **relative names** under an already-authorized local root, never
/// general-purpose URL strings. All mutating operations are exclusive renames on that root.
enum OrganizerFS {
    static let trash = ".flayer-organizer-trash-v1"
    static let maxBatch = 128
    static let dirFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    static let exclusive = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)

    struct Key: Codable, Equatable, Hashable, Sendable {
        let device: Int32
        let inode: UInt64
        let birthSec: Int
        let birthNano: Int
        init(_ s: stat) {
            device = s.st_dev; inode = s.st_ino
            birthSec = s.st_birthtimespec.tv_sec; birthNano = s.st_birthtimespec.tv_nsec
        }
    }

    struct FileStamp: Codable, Equatable, Sendable {
        let key: Key
        let bytes: Int64
        let modifiedSec: Int
        let modifiedNano: Int
        init(_ s: stat) {
            key = Key(s); bytes = s.st_size
            modifiedSec = s.st_mtimespec.tv_sec; modifiedNano = s.st_mtimespec.tv_nsec
        }
    }

    final class FD {
        let value: Int32
        init(_ raw: Int32) throws {
            guard raw >= 0 else { throw OrganizerFS.error(errno) }; value = raw
        }
        deinit { _ = Darwin.close(value) }
    }

    static func error(_ code: Int32) -> LocalFileOrganizer.Failure {
        switch code {
        case ENOENT: return .notFound
        case EEXIST, ENOTEMPTY: return .destinationExists
        case EACCES, EPERM, EROFS: return .notWritable
        case ELOOP, ENOTDIR: return .unsafePath
        case EXDEV, ENOTSUP, EINVAL: return .unsupportedFilesystem
        default: return .io(code)
        }
    }

    static func named(_ path: String, allowTrash: Bool = false) throws -> [String] {
        let parts = path.components(separatedBy: "/")
        guard !path.isEmpty, path.utf8.count < Int(PATH_MAX), parts.count <= 64,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= Int(NAME_MAX)
                  && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
                  && !$0.contains("\\") && !$0.contains(":") }),
              parts.allSatisfy({ !$0.hasPrefix(".") || (allowTrash && $0 == trash) }),
              !parts.dropFirst().contains(trash),
              allowTrash || parts.first != trash else { throw LocalFileOrganizer.Failure.unsafePath }
        return parts
    }

    static func canonicalKey(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased(with: Locale(identifier: "en_US_POSIX"))
    }

    static func validateURL(_ u: URL) throws -> String {
        let p = u.path
        guard u.isFileURL, (u.host ?? "").isEmpty, u.query == nil, u.fragment == nil,
              p.hasPrefix("/"), !p.utf8.contains(0), p.utf8.count < Int(PATH_MAX),
              !p.split(separator: "/", omittingEmptySubsequences: true).contains(where: { $0 == "." || $0 == ".." })
        else { throw LocalFileOrganizer.Failure.unsafeRoot }
        return p
    }

    /// Foundation spells the system-provided Darwin temporary directory /var/... even
    /// after resolvingSymlinksInPath(). Normalize only known *root-owned OS aliases*
    /// with their exact, verified targets. Never realpath an arbitrary registered/user path.
    static func systemSpelling(_ path: String) throws -> String {
        for component in ["var", "tmp", "etc"] {
            let alias = "/" + component
            guard path == alias || path.hasPrefix(alias + "/") else { continue }
            var s = stat()
            guard lstat(alias, &s) == 0 else { throw error(errno) }
            if s.st_mode & mode_t(S_IFMT) != mode_t(S_IFLNK) { return path }
            guard s.st_uid == 0 else { throw LocalFileOrganizer.Failure.unsafePath }
            var bytes = [UInt8](repeating: 0, count: 256)
            let n = bytes.withUnsafeMutableBytes { Darwin.readlink(alias, $0.baseAddress!, $0.count) }
            guard n > 0, n < bytes.count else { throw LocalFileOrganizer.Failure.unsafePath }
            let target = String(decoding: bytes.prefix(n), as: UTF8.self)
            guard target == "private/" + component || target == "/private/" + component else { throw LocalFileOrganizer.Failure.unsafePath }
            return "/private" + path
        }
        return path
    }

    static func directory(_ path: String) throws -> FD {
        try FD(Darwin.open(systemSpelling(path), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY))
    }

    static func exactName(_ fd: FD, _ supplied: String) throws {
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let result = bytes.withUnsafeMutableBufferPointer { fcntl(fd.value, F_GETPATH, $0.baseAddress!) }
        guard result == 0 else { throw error(errno) }
        guard String(cString: bytes).split(separator: "/").last.map(String.init) == supplied else {
            throw LocalFileOrganizer.Failure.ambiguousPlan
        }
    }
    static func info(_ f: FD) throws -> stat {
        var s = stat()
        guard fstat(f.value, &s) == 0 else { throw error(errno) }; return s
    }
    static func writable(_ f: FD) throws {
        let s = try info(f)
        guard s.st_mode & 0o222 != 0, faccessat(f.value, ".", W_OK | X_OK, 0) == 0
        else { throw LocalFileOrganizer.Failure.notWritable }
    }

    static func localRoot(_ u: URL) throws -> (FD, Key) {
        let path = try validateURL(u)
        let components = path.split(separator: "/").map { $0.lowercased() }
        guard path != "/", !components.contains("cloudstorage"), !components.contains("mobile documents"),
              !components.contains(".fileprovider") else { throw LocalFileOrganizer.Failure.unsafeRoot }
        let f = try directory(path)
        var v = statfs()
        guard fstatfs(f.value, &v) == 0 else { throw error(errno) }
        let type = withUnsafeBytes(of: &v.f_fstypename) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        guard v.f_flags & UInt32(MNT_LOCAL) != 0, ["apfs", "hfs"].contains(type) else { throw LocalFileOrganizer.Failure.unsupportedFilesystem }
        guard v.f_flags & UInt32(MNT_RDONLY) == 0 else { throw LocalFileOrganizer.Failure.notWritable }
        guard (try u.resourceValues(forKeys: [.isUbiquitousItemKey])).isUbiquitousItem != true else { throw LocalFileOrganizer.Failure.unsafeRoot }
        try writable(f); return (f, Key(try info(f)))
    }

    static func privateDirectory(_ parent: FD, _ name: String, create: Bool) throws -> FD {
        if create && mkdirat(parent.value, name, 0o700) != 0 && errno != EEXIST { throw error(errno) }
        let f = try FD(openat(parent.value, name, dirFlags))
        let s = try info(f)
        guard s.st_uid == geteuid(), (s.st_mode & 0o077) == 0, s.st_dev == (try info(parent)).st_dev else {
            throw LocalFileOrganizer.Failure.untrustedStorage
        }
        try writable(f); return f
    }

    static func parent(_ path: String, root: FD, key: Key, trashOK: Bool = false) throws -> (FD, String) {
        let bits = try named(path, allowTrash: trashOK)
        var f = root
        for bit in bits.dropLast() {
            if bit == trash {
                f = try privateDirectory(f, bit, create: false)
            } else {
                f = try FD(openat(f.value, bit, dirFlags))
            }
            try exactName(f, bit)
            guard (try info(f)).st_dev == key.device else { throw LocalFileOrganizer.Failure.unsupportedFilesystem }
        }
        try writable(f)
        return (f, bits[bits.count - 1])
    }

    static func stamp(_ dir: FD, _ name: String, device: Int32) throws -> FileStamp? {
        var s = stat()
        guard fstatat(dir.value, name, &s, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno; if code == ENOENT { return nil }; throw error(code)
        }
        guard s.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), s.st_nlink == 1 else { throw LocalFileOrganizer.Failure.notRegularFile }
        guard s.st_dev == device else { throw LocalFileOrganizer.Failure.unsupportedFilesystem }
        let file = try FD(openat(dir.value, name, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC))
        try exactName(file, name)
        guard FileStamp(try info(file)) == FileStamp(s) else { throw LocalFileOrganizer.Failure.changed }
        return FileStamp(s)
    }

    static func sync(_ f: FD) throws {
        guard fsync(f.value) == 0 else { throw error(errno) }
    }

    /// The kernel re-resolves both full names *under the root*, refuses symlinks and never
    /// replaces a destination. If this combination is unsupported there is no copy/remove fallback.
    static func move(_ step: OrganizerStep, backwards: Bool, root: FD, key: Key) throws {
        let a = backwards ? step.to : step.from, b = backwards ? step.from : step.to
        let (ad, an) = try parent(a, root: root, key: key, trashOK: true)
        let (bd, bn) = try parent(b, root: root, key: key, trashOK: true)
        guard let targetParent = step.toParent, Key(try info(ad)) == (backwards ? targetParent : step.fromParent),
              Key(try info(bd)) == (backwards ? step.fromParent : targetParent) else { throw LocalFileOrganizer.Failure.changed }
        guard try stamp(ad, an, device: key.device) == step.file else { throw LocalFileOrganizer.Failure.changed }
        guard try stamp(bd, bn, device: key.device) == nil else { throw LocalFileOrganizer.Failure.destinationExists }
        guard renameatx_np(root.value, a, root.value, b, exclusive) == 0 else { throw error(errno) }
        // After a simultaneous non-cooperating edit, never claim a foreign file as our result.
        guard try stamp(bd, bn, device: key.device) == step.file else { throw LocalFileOrganizer.Failure.changed }
        try sync(ad); try sync(bd)
    }
}
