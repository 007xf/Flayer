import Darwin
import Foundation

/// Identity of the regular cache file selected for validation. A late check
/// must not attach or unlink a replacement written during its suspension.
struct OnlineSubtitleCacheEntry: Equatable, Sendable {
    let url: URL
    private let device: dev_t, inode: ino_t, bytes: off_t
    private let seconds: Int, nanos: Int

    init?(_ url: URL) {
        guard url.isFileURL else { return nil }
        var info = stat()
        guard Darwin.lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= Int64(SubtitleTranslationService.maximumInputBytes) else { return nil }
        self.url = url; device = info.st_dev; inode = info.st_ino; bytes = info.st_size
        seconds = info.st_mtimespec.tv_sec; nanos = info.st_mtimespec.tv_nsec
    }

    var isUnchanged: Bool { Self(url) == self }

    private func matches(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_dev == device && info.st_ino == inode
            && info.st_size == bytes && info.st_mtimespec.tv_sec == seconds && info.st_mtimespec.tv_nsec == nanos
    }

    /// Also false for a file that cannot be read: it makes room for one new download instead of blocking the result for good.
    func contentIsUsable() async -> Bool {
        await DownloadedSubtitleContent.isSubtitle { self.readIfUnchanged() }
    }

    private func readIfUnchanged() -> Data? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, matches(info),
              let data = try? file.read(upToCount: Int(bytes) + 1), data.count == Int(bytes),
              fstat(fd, &info) == 0, matches(info) else { return nil }
        return data
    }

    func removeIfUnchanged() -> Bool {
        guard isUnchanged else { return false }
        return Darwin.unlink(url.path) == 0
    }
}
