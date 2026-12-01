import Darwin
import Foundation
import NetFS

/// A saved SMB share. The URL never carries a password: macOS NetAuth asks for
/// credentials (or uses the user's own Keychain entry) when the share mounts.
public struct FlayerSMBShare: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var url: URL
    public var guest: Bool

    public init(id: UUID = UUID(), name: String, url: URL, guest: Bool = false) {
        self.id = id; self.name = name; self.url = url; self.guest = guest
    }
}

public enum NetworkShareURL {
    /// smb:// with a host; an optional user name is kept, a password, query or
    /// fragment is rejected, and the path (Unicode share names included) is
    /// percent-encoded. A bare "host/share" gets the smb scheme.
    public static func validate(_ text: String) throws -> URL {
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.contains("://") { raw = "smb://" + raw.drop { $0 == "/" } }
        guard let separator = raw.range(of: "://"), raw[..<separator.lowerBound].lowercased() == "smb" else {
            throw invalid(FL("只支持 smb:// 地址"))
        }
        let rest = raw[separator.upperBound...]
        guard !rest.contains("?"), !rest.contains("#") else { throw invalid(FL("SMB 地址不能包含查询参数")) }
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        var authority = String(rest[..<slash])
        let path = String(rest[slash...])
        var user: String?
        if let at = authority.lastIndex(of: "@") {
            let info = String(authority[..<at])
            guard !info.contains(":") else { throw invalid(FL("不要在地址中填写密码，连接时系统会安全地询问")) }
            user = info.removingPercentEncoding ?? info
            authority = String(authority[authority.index(after: at)...])
        }
        var host = authority
        var port: Int?
        if let colon = authority.lastIndex(of: ":"), !authority.hasSuffix("]") {
            guard let value = Int(authority[authority.index(after: colon)...]), (1...65535).contains(value) else { throw invalid(FL("端口无效")) }
            port = value
            host = String(authority[..<colon])
        }
        guard !host.isEmpty, !host.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "\\" }) else { throw invalid(FL("请填写服务器地址")) }
        var parts = URLComponents()
        parts.scheme = "smb"
        parts.user = user.flatMap { $0.isEmpty ? nil : $0 }
        parts.host = host
        parts.port = port
        let decoded = path.removingPercentEncoding ?? path
        guard !decoded.contains("\0"), !decoded.split(separator: "/").contains("..") else { throw invalid(FL("共享路径无效")) }
        parts.path = decoded
        guard let url = parts.url else { throw invalid(FL("SMB 地址无效")) }
        return url
    }

    /// The share (first path component) a URL refers to, if any.
    public static func shareName(_ url: URL) -> String? {
        url.pathComponents.first { $0 != "/" }
    }

    private static func invalid(_ message: String) -> FlayerError { FlayerError(category: .unsupportedFormat, message: message) }
}

public protocol NetworkShareMounting: Sendable {
    /// Returns the local mount point of the share.
    func mount(_ url: URL, guest: Bool) async throws -> URL
    func unmount(_ volume: URL) async throws
}

/// Mounts SMB shares with NetFS. Flayer never sees the SMB password: NetAuth uses
/// the user's own Keychain item for the server or shows the system sign-in
/// dialog. A share that is already mounted is reused.
public final class NetFSShareMounter: NetworkShareMounting {
    public init() {}

    // The NetFS option keys are CFSTR macros that Swift does not import.
    static func openOptions(guest: Bool) -> [String: Any] {
        var options: [String: Any] = ["UIOption": "AllowUI"]
        if guest { options["Guest"] = true }
        return options
    }
    static let mountOptions: [String: Any] = ["SoftMount": true]

    public func mount(_ url: URL, guest: Bool) async throws -> URL {
        if let existing = Self.existingMount(for: url) { return existing }
        let request = PendingMount()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                guard request.install(continuation) else { return }
                let open = NSMutableDictionary(dictionary: Self.openOptions(guest: guest))
                let mount = NSMutableDictionary(dictionary: Self.mountOptions)
                var requestID: AsyncRequestID?
                let status = NetFSMountURLAsync(url as CFURL, nil, nil, nil, open, mount, &requestID, DispatchQueue.global(qos: .userInitiated)) { status, _, mountpoints in
                    let paths = mountpoints.map { ($0 as NSArray).compactMap { $0 as? String } } ?? []
                    if status == 0, let first = paths.first { request.finish(.success(URL(fileURLWithPath: first, isDirectory: true))) }
                    else if status == EEXIST, let existing = Self.existingMount(for: url) { request.finish(.success(existing)) }
                    else { request.finish(.failure(Self.error(for: status == 0 ? ENOENT : status))) }
                }
                if status != 0 { request.finish(.failure(Self.error(for: status))) }
                else { request.started(requestID) }
            }
        } onCancel: {
            request.cancel()
        }
    }

    public func unmount(_ volume: URL) async throws {
        do { try await FileManager.default.unmountVolume(at: volume, options: []) }
        catch { throw FlayerError(category: .permissionDenied, message: FL("无法断开网络共享，可能仍有文件在使用中")) }
    }

    /// A mounted volume whose remount URL names the same host and share.
    static func existingMount(for url: URL) -> URL? {
        guard let host = url.host?.lowercased(), let share = NetworkShareURL.shareName(url)?.lowercased() else { return nil }
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeURLForRemountingKey], options: [.skipHiddenVolumes]) ?? []
        return volumes.first { volume in
            guard let remount = (try? volume.resourceValues(forKeys: [.volumeURLForRemountingKey]))?.volumeURLForRemounting,
                  remount.scheme?.lowercased() == "smb" else { return false }
            return remount.host?.lowercased() == host && NetworkShareURL.shareName(remount)?.lowercased() == share
        }
    }

    /// NetFS returns errno values (positive) and OSStatus / NetAuth codes (negative).
    static func error(for status: Int32) -> FlayerError {
        switch status {
        case -128: return FlayerError(category: .cancelled, message: FL("已取消连接网络共享"))
        case EAUTH, EACCES, EPERM, -5045, -5046, -5999, -5997:
            return FlayerError(category: .permissionDenied, message: FL("没有访问此共享的权限，请检查用户名和密码"), detail: "NetFS \(status)")
        case -6004: return FlayerError(category: .permissionDenied, message: FL("此服务器不允许以访客身份连接"), detail: "NetFS \(status)")
        case -5998, -6003, ENOENT: return FlayerError(category: .fileNotFound, message: FL("服务器上没有可访问的共享"), detail: "NetFS \(status)")
        case ETIMEDOUT: return FlayerError(category: .timeout, message: FL("连接 SMB 服务器超时"), detail: "NetFS \(status)", recoveries: [.retry])
        case EHOSTUNREACH, ECONNREFUSED, ENETUNREACH, EHOSTDOWN, ENETDOWN:
            return FlayerError(category: .network, message: FL("无法连接到 SMB 服务器"), detail: "NetFS \(status)", recoveries: [.retry])
        default: return FlayerError(category: .network, message: FL("无法挂载网络共享"), detail: "NetFS \(status)", recoveries: [.retry])
        }
    }

    /// Resumes the continuation once, whether NetFS reports, fails to start or the task is cancelled.
    /// A cancelled NetFS request never calls its block, so cancellation resumes it here.
    private final class PendingMount: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<URL, Error>?
        private var requestID: AsyncRequestID?
        private var cancelled = false
        private var done = false

        /// False when the task was cancelled first; the continuation is then already resumed.
        func install(_ continuation: CheckedContinuation<URL, Error>) -> Bool {
            lock.lock()
            if cancelled { done = true; lock.unlock(); continuation.resume(throwing: CancellationError()); return false }
            self.continuation = continuation
            lock.unlock()
            return true
        }

        func started(_ id: AsyncRequestID?) {
            lock.lock()
            requestID = id
            let cancelNow = cancelled
            lock.unlock()
            if cancelNow, let id { _ = NetFSMountURLCancel(id) }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let id = requestID
            lock.unlock()
            if let id { _ = NetFSMountURLCancel(id) }
            finish(.failure(CancellationError()))
        }

        func finish(_ result: Result<URL, Error>) {
            lock.lock()
            guard !done, let continuation else { lock.unlock(); return }
            done = true; self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
        }
    }
}

/// One row of a mounted share folder.
public struct NetworkShareEntry: Identifiable, Hashable, Sendable {
    public enum Kind: Sendable { case folder, media, subtitle }
    public var id: URL { url }
    public let url: URL
    public let name: String
    public let kind: Kind
    public let size: Int64?
    public let modified: Date?
    /// For providers that address items by an opaque identifier instead of a URL (none does yet).
    public var itemID: String? = nil
    /// Entity tag returned by a WebDAV listing (nil for folders and non-WebDAV sources).
    public var etag: String? = nil
}

public enum NetworkShareBrowser {
    /// NAS housekeeping folders that are never media.
    static let ignoredNames: Set<String> = ["@eadir", "#recycle", "#snapshot", "$recycle.bin", "system volume information", ".appledouble"]

    /// Lists off the main actor: a slow share must not stall the UI.
    public static func list(_ folder: URL) async throws -> [NetworkShareEntry] {
        try await Task.detached(priority: .userInitiated) { try entries(in: folder) }.value
    }

    /// Folders, media files and subtitles; hidden files skipped; folders first,
    /// then Finder order (localizedStandardCompare, so "2" sorts before "10").
    public static func entries(in folder: URL) throws -> [NetworkShareEntry] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isHiddenKey, .fileSizeKey, .contentModificationDateKey]
        let items: [URL]
        do { items = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) }
        catch { throw FlayerError(category: .fileNotFound, message: FL("无法读取此文件夹"), detail: (error as NSError).code.description, recoveries: [.retry]) }
        let entries = items.compactMap { url -> NetworkShareEntry? in
            let name = url.lastPathComponent
            guard !isIgnored(name: name) else { return nil }
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isHidden == true { return nil }
            guard let kind = kind(of: url, isFolder: values?.isDirectory == true) else { return nil }
            return NetworkShareEntry(url: url, name: name, kind: kind, size: values?.fileSize.map(Int64.init),
                                     modified: values?.contentModificationDate)
        }
        return sorted(entries)
    }

    /// Dot files and NAS housekeeping folders.
    static func isIgnored(name: String) -> Bool { name.hasPrefix(".") || ignoredNames.contains(name.lowercased()) }

    /// Folder, media file or subtitle; nil for everything else.
    static func kind(of url: URL, isFolder: Bool) -> NetworkShareEntry.Kind? {
        if isFolder { return .folder }
        if PlaylistStore.isMediaFile(url) { return .media }
        if SubtitleLocator.subtitleExtension(of: url) != nil { return .subtitle }
        return nil
    }

    /// Folders first, then Finder order.
    static func sorted(_ entries: [NetworkShareEntry]) -> [NetworkShareEntry] {
        entries.sorted { a, b in
            if (a.kind == .folder) != (b.kind == .folder) { return a.kind == .folder }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// Kernel mount facts read from `statfs` / `getfsstat`; tests inject values directly.
    public struct MountedVolumeInfo: Equatable, Sendable {
        public let mountPoint: URL
        public let fileSystemType: String
        public let mountSource: String
        public let flags: UInt32
        public let extendedFlags: UInt32

        public init(mountPoint: URL, fileSystemType: String, mountSource: String = "", flags: UInt32 = 0, extendedFlags: UInt32 = 0) {
            self.mountPoint = mountPoint
            self.fileSystemType = fileSystemType
            self.mountSource = mountSource
            self.flags = flags
            self.extendedFlags = extendedFlags
        }
    }

    private static let networkFileSystemTypes: Set<String> = ["smbfs", "afpfs", "nfs", "webdav", "ftp", "cifs"]
    private static let fuseFileSystemTypes: Set<String> = ["macfuse", "osxfuse", "osxfusefs", "fusefs", "fuse", "fuse-t", "fuset"]

    /// Decides from the mount's filesystem type name, source device and `statfs` flags (never by volume name)
    /// whether a mount belongs in 已挂载网络卷: network shares (SMB/AFP/NFS/WebDAV) and user-mounted FUSE /
    /// NFS-loopback volumes (such as QuarkFS's macFUSE mount under `~/Quark`). System volumes, local disks,
    /// disk images and the boot volume stay out.
    public static func shouldListAsNetworkVolume(_ volume: MountedVolumeInfo) -> Bool {
        let path = volume.mountPoint.standardizedFileURL.path
        guard !path.isEmpty, path != "/" else { return false }
        let excludedFlags = UInt32(MNT_ROOTFS) | UInt32(MNT_DONTBROWSE) | UInt32(MNT_AUTOMOUNTED)
        guard (volume.flags & excludedFlags) == 0 else { return false }
        guard (volume.extendedFlags & UInt32(MNT_EXT_ROOT_DATA_VOL)) == 0 else { return false }
        if path == "/dev" || path.hasPrefix("/dev/")
            || path == "/System" || path.hasPrefix("/System/")
            || path == "/Library" || path.hasPrefix("/Library/")
            || path == "/private/var/vm" || path.hasPrefix("/private/var/vm/")
            || path == "/private/var/db" || path.hasPrefix("/private/var/db/") {
            return false
        }
        let source = volume.mountSource.lowercased()
        if source.hasPrefix("/dev/disk") || source.hasPrefix("/dev/rdisk") { return false }
        let fsType = volume.fileSystemType.lowercased()
        if networkFileSystemTypes.contains(fsType) { return true }
        if fuseFileSystemTypes.contains(fsType)
            || fsType.hasPrefix("macfuse_") || fsType.hasPrefix("osxfuse_")
            || fsType.hasPrefix("fuse_") || fsType.hasPrefix("fuse-") {
            return true
        }
        return false
    }

    /// Reads the kernel mount table without blocking on unresponsive shares (`MNT_NOWAIT`).
    public static func systemMounts() -> [MountedVolumeInfo] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        var buffer = Array<statfs>(repeating: .init(), count: Int(count) + 8)
        let actual = getfsstat(&buffer, Int32(buffer.count * MemoryLayout<statfs>.size), MNT_NOWAIT)
        guard actual > 0 else { return [] }
        return buffer.prefix(Int(actual)).compactMap { fs -> MountedVolumeInfo? in
            let mountPath = cString(fs.f_mntonname)
            guard !mountPath.isEmpty else { return nil }
            return MountedVolumeInfo(
                mountPoint: URL(fileURLWithPath: mountPath, isDirectory: true),
                fileSystemType: cString(fs.f_fstypename),
                mountSource: cString(fs.f_mntfromname),
                flags: fs.f_flags,
                extendedFlags: fs.f_flags_ext
            )
        }
    }

    private static func cString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// Mounted network shares and user-mounted FUSE / NFS-loopback volumes (SMB, AFP, NFS, WebDAV, macFUSE, FUSE-T).
    public static func mountedNetworkVolumes(mounts: () -> [MountedVolumeInfo] = NetworkShareBrowser.systemMounts) -> [URL] {
        var seen = Set<String>()
        return mounts()
            .filter(shouldListAsNetworkVolume)
            .map { $0.mountPoint.standardizedFileURL }
            .filter { seen.insert($0.path).inserted }
            .sorted { a, b in
                let order = a.lastPathComponent.localizedStandardCompare(b.lastPathComponent)
                return order == .orderedSame ? a.path < b.path : order == .orderedAscending
            }
    }
}
