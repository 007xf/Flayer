import AppKit
import CryptoKit
import Foundation

/// Single-instance coordination. When `GeneralSettings.singleInstance` is enabled and
/// another Flayer is already running, OSS file-open requests are forwarded to it
/// through a per-user local socket and this process exits. No launch data is broadcast.
@MainActor
public final class InstanceCoordinator {
    public static let shared = InstanceCoordinator(base: FlayerStorageLocations.applicationSupport)

    /// The PID file of the instance that receives forwarded launches.
    let lockURL: URL
    /// Private hand-over files for forwarded command lines that carry request headers.
    let forwardDirectory: URL
    private var lockFD: Int32 = -1
    private var listener: LaunchSocket?
    private var fallbackHandler: ((LaunchOptions) -> Void)?
    private var socketURL: URL {
        let direct = lockURL.deletingLastPathComponent().appendingPathComponent("open.sock")
        if direct.path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) { return direct }
        // sockaddr_un.sun_path is short on Darwin. Keep deep profiles distinct and use a private directory.
        let key = SHA256.hash(data: Data(lockURL.standardizedFileURL.resolvingSymlinksInPath().path.utf8)).prefix(12)
            .map { String(format: "%02x", $0) }.joined()
        return URL(fileURLWithPath: "/private/tmp/flayer-ipc-\(getuid())-\(key)", isDirectory: true).appendingPathComponent("open.sock")
    }

    private func prepareSocketDirectory(_ endpoint: URL) -> Bool {
        let directory = endpoint.deletingLastPathComponent()
        if directory.standardizedFileURL == lockURL.deletingLastPathComponent().standardizedFileURL { return true }
        if mkdir(directory.path, 0o700) != 0 && errno != EEXIST { return false }
        var st = stat()
        return lstat(directory.path, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR && st.st_uid == getuid() && st.st_mode & 0o077 == 0
    }

    init(base: URL) {
        lockURL = base.appendingPathComponent("instance.lock")
        forwardDirectory = base.appendingPathComponent("forward", isDirectory: true)
    }

    /// Returns true when this process owns the instance lock / is the only instance. The first
    /// instance records its PID even when single-instance is off, so a later /current finds it.
    public func acquire(singleInstance: Bool) -> Bool {
        if lockFD >= 0 { return true }
        let parent = lockURL.deletingLastPathComponent()
        do { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { return !singleInstance }
        // Stable lock inode: the PID marker may disappear, but this inode is never unlinked.
        let fd = open(parent.appendingPathComponent(".instance-owner").path, O_RDWR|O_CREAT|O_NOFOLLOW|O_CLOEXEC, 0o600)
        guard fd >= 0 else { return !singleInstance }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1, fchmod(fd, 0o600) == 0, flock(fd, LOCK_EX|LOCK_NB) == 0 else {
            close(fd); return !singleInstance
        }
        lockFD = fd
        removeForwardPayloads()
        let endpoint = socketURL
        guard prepareSocketDirectory(endpoint) else { flock(lockFD, LOCK_UN); close(lockFD); lockFD = -1; return true }
        listener = LaunchSocket.listen(at: endpoint.path) { [weak self] id in
            Task { @MainActor in
                guard let self, self.lockFD >= 0, let payload = self.readForwardPayload(id) else { return }
                let options = CLIParser.parse(arguments: payload.arguments, currentDirectory: payload.directory)
                guard Self.permitsForwarded(options), !options.files.isEmpty || !options.playlistFiles.isEmpty || options.hasLaunchActions else { return }
                (self.openHandler ?? self.fallbackHandler)?(options)
            }
        }
        guard listener != nil else {
            // If this profile cannot host private IPC, do not strand future launches behind an unusable lock.
            flock(lockFD, LOCK_UN); close(lockFD); lockFD = -1; return true
        }
        try? "\(getpid())".data(using: .utf8)?.write(to: lockURL, options: .atomic)
        return true
    }

    /// Cross-process forwarding may open media, not authorize new device actions or request credentials.
    static func permitsForwarded(_ options: LaunchOptions) -> Bool {
        !options.fromClipboard && !options.screenshot && !options.camera && options.analogTVChannel == nil &&
        options.digitalTVChannel == nil && !options.dvd && options.cdDrive == nil && options.configName == nil &&
        options.userAgent == nil && options.referer == nil && options.headers.isEmpty &&
        options.files.allSatisfy { source in
            (source.kind == .file || source.kind == .url) && source.userAgent == nil && source.referer == nil &&
            source.headers.isEmpty && source.url.user == nil && source.url.password == nil
        }
    }

    /// Forwards this launch to the running instance before quitting: the command line and the
    /// directory it was typed in, so the receiver parses it exactly as this process did (playlist
    /// expansion, /sort, /randomize, relative paths). `urls` stays for receivers that predate it.
    /// It is addressed to the lock owner: other instances (/new, or single-instance off) ignore it.
    @discardableResult
    public func forwardToRunningInstance(arguments: [String], directory: String, urls: [URL]) -> Bool {
        guard let id = writeForwardPayload(arguments: arguments, directory: directory) else { return false }
        // A concurrent first launch may have acquired its lock just before binding its socket.
        for attempt in 0..<5 {
            if LaunchSocket.send(id, to: socketURL.path) { return true }
            guard attempt < 4, !FileManager.default.fileExists(atPath: socketURL.path) else { break }
            Thread.sleep(forTimeInterval: 0.025)
        }
        unlink(forwardDirectory.appendingPathComponent(id + ".json").path)
        return false
    }

    #if DEBUG
    /// In-process compatibility fixture for the previous CLI envelope. Never registered as external IPC.
    func forwardUserInfo(arguments: [String], directory: String, urls: [URL], target: pid_t? = nil) -> [String: Any]? {
        var userInfo: [String: Any]
        if arguments.contains(where: Self.carriesRequestDetails) {
            guard let id = writeForwardPayload(arguments: arguments, directory: directory) else { return nil }
            userInfo = ["forward": id]
        } else {
            userInfo = ["arguments": arguments, "directory": directory, "urls": urls.map(\.absoluteString)]
        }
        if let target { userInfo["target"] = Int(target) }
        return userInfo
    }

    #endif

    /// Set by the Flayer frontend so launches forwarded from a second process go through
    /// its coordinator rather than the classic AppState player.
    public var openHandler: (@MainActor (LaunchOptions) -> Void)?

    /// Installs the receiver for forwarded open requests.
    public func installReceiver(app: AppState) {
        fallbackHandler = { [weak app] in app?.handleLaunchOptions($0) }
    }

    #if DEBUG
    /// Tests the previous in-process envelope decoder: the Flayer frontend's handler when installed, otherwise the
    /// classic player, each given the same LaunchOptions a local launch would produce.
    func receive(_ userInfo: [AnyHashable: Any]?, fallback: (LaunchOptions) -> Void) {
        // Addressed to another instance; checked before a hand-over file is read (and deleted).
        if let target = userInfo?["target"] as? Int, target != Int(getpid()) { return }
        let options: LaunchOptions
        if let id = userInfo?["forward"] as? String {
            guard let payload = readForwardPayload(id) else { return }
            options = CLIParser.parse(arguments: payload.arguments, currentDirectory: payload.directory)
        } else if let arguments = userInfo?["arguments"] as? [String] {
            options = CLIParser.parse(arguments: arguments, currentDirectory: userInfo?["directory"] as? String)
        } else if let strings = userInfo?["urls"] as? [String] {
            let urls = strings.compactMap(URL.init(string:))
            options = CLIParser.parse(arguments: urls.map { $0.isFileURL ? $0.path : $0.absoluteString })
        } else { return }
        guard !options.files.isEmpty || !options.playlistFiles.isEmpty || options.hasLaunchActions else { return }
        if let openHandler { openHandler(options) } else { fallback(options) }
    }

    #endif

    public func release() {
        guard lockFD >= 0 else { return }
        listener?.stop(); listener = nil
        let socketFolder = socketURL.deletingLastPathComponent()
        if socketFolder.standardizedFileURL != lockURL.deletingLastPathComponent().standardizedFileURL { rmdir(socketFolder.path) }
        try? FileManager.default.removeItem(at: lockURL)
        removeForwardPayloads()
        flock(lockFD, LOCK_UN); close(lockFD); lockFD = -1
    }

    private static func carriesRequestDetails(_ argument: String) -> Bool {
        let lower = argument.lowercased()
        return ["/headers", "/user_agent", "/referer"].contains { lower.hasPrefix($0 + "=") || lower.hasPrefix($0 + ":") }
    }

    /// Writes the payload to `<forward>/<uuid>.json`, readable by this user only (0700 folder, 0600 file).
    private func writeForwardPayload(arguments: [String], directory: String) -> String? {
        let fm = FileManager.default
        var folderInfo = stat()
        guard (try? fm.createDirectory(at: forwardDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil,
              lstat(forwardDirectory.path, &folderInfo) == 0, folderInfo.st_mode & S_IFMT == S_IFDIR, folderInfo.st_uid == getuid(),
              (try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: forwardDirectory.path)) != nil,
              arguments.count <= 4096, let data = try? JSONSerialization.data(withJSONObject: ["arguments": arguments, "directory": directory]), data.count <= 1 << 20 else { return nil }
        // Payloads can carry Cookie values: keep them out of backups.
        var folder = forwardDirectory, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        removeStaleForwardPayloads()
        let id = UUID().uuidString
        let fd = open(forwardDirectory.appendingPathComponent(id + ".json").path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard (try? handle.write(contentsOf: data)) != nil else { return nil }
        return id
    }

    /// Reads and deletes one payload. It must be a regular file owned by this user, private to it,
    /// at most 30 seconds old and small; anything else is discarded.
    private func readForwardPayload(_ id: String) -> (arguments: [String], directory: String?)? {
        var dirInfo = stat()
        guard lstat(forwardDirectory.path, &dirInfo) == 0, dirInfo.st_mode & S_IFMT == S_IFDIR,
              dirInfo.st_uid == getuid(), dirInfo.st_mode & 0o077 == 0, let uuid = UUID(uuidString: id) else { return nil }
        let path = forwardDirectory.appendingPathComponent(uuid.uuidString + ".json").path
        defer { unlink(path); removeStaleForwardPayloads() }
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              info.st_size <= 1 << 20, abs(Date().timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec)) <= 30,
              let data = try? handle.read(upToCount: (1 << 20) + 1), data.count <= 1 << 20,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arguments = object["arguments"] as? [String] else { return nil }
        return (arguments, object["directory"] as? String)
    }

    /// Hand-over files nobody picked up (the receiver quit first) do not outlive their 30 seconds.
    private func removeStaleForwardPayloads() { removeForwardPayloads(olderThan: 30) }

    /// The lock owner starting or quitting: no pending hand-over can still be read.
    func removeForwardPayloads(olderThan age: TimeInterval = 0) {
        var dirInfo = stat()
        guard lstat(forwardDirectory.path, &dirInfo) == 0, dirInfo.st_mode & S_IFMT == S_IFDIR,
              dirInfo.st_uid == getuid(), dirInfo.st_mode & 0o077 == 0 else { return }
        let items = (try? FileManager.default.contentsOfDirectory(at: forwardDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for item in items where item.pathExtension == "json" {
            let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(modified) >= age { try? FileManager.default.removeItem(at: item) }
        }
    }

}

/// A fixed-size opaque record travels over a private AF_UNIX stream. Both ends verify the
/// local kernel's UID and peer process image. CLI flags are screened a second time in the receiver.
private final class LaunchSocket: @unchecked Sendable {
    private let path: String
    private let source: DispatchSourceRead
    private init(path: String, descriptor: Int32, onID: @escaping @Sendable (String) -> Void) {
        self.path = path
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: DispatchQueue(label: "app.flayer.private-launch"))
        source.setCancelHandler { close(descriptor) }
        source.setEventHandler {
            let incoming = accept(descriptor, nil, nil)
            guard incoming >= 0 else { return }
            defer { close(incoming) }
            Self.configure(incoming)
            guard Self.sameApplication(incoming), let bytes = Self.readExactly(36, from: incoming),
                  let id = String(bytes: bytes, encoding: .utf8), UUID(uuidString: id)?.uuidString == id else { return }
            onID(id); _ = Self.sendAll([1], to: incoming)
        }
        source.resume()
    }

    static func listen(at path: String, onID: @escaping @Sendable (String) -> Void) -> LaunchSocket? {
        guard var addr = address(path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid(), unlink(path) == 0 else { close(fd); return nil }
        }
        let result = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        } }
        guard result == 0 else { close(fd); return nil }
        guard chmod(path, 0o600) == 0, Darwin.listen(fd, 8) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            close(fd); unlink(path); return nil
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return LaunchSocket(path: path, descriptor: fd, onID: onID)
    }

    func stop() { source.cancel(); unlink(path) }

    static func send(_ id: String, to path: String) -> Bool {
        guard var addr = address(path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }; configure(fd)
        let connected = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        } }
        return connected == 0 && sameApplication(fd) && sendAll(Array(id.utf8), to: fd) && readExactly(1, from: fd) == [1]
    }

    private static func address(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8CString), count = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count <= count else { return nil }
        address.sun_family = sa_family_t(AF_UNIX); address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        return address
    }

    private static func configure(_ fd: Int32) {
        var value: Int32 = 1, timeout = timeval(tv_sec: 1, tv_usec: 0)
        // Darwin may carry the nonblocking flag from the listening socket into accept().
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &value, socklen_t(MemoryLayout.size(ofValue: value)))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
    }

    private static func sameApplication(_ fd: Int32) -> Bool {
        var uid = uid_t.max, gid = gid_t.max, pid: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return false }
        func image(_ process: pid_t) -> stat? {
            var path = [CChar](repeating: 0, count: 4096), result = stat()
            guard proc_pidpath(process, &path, UInt32(path.count)) > 0, lstat(path, &result) == 0 else { return nil }
            return result
        }
        guard let peer = image(pid), let own = image(getpid()) else { return false }
        return peer.st_dev == own.st_dev && peer.st_ino == own.st_ino
    }

    private static func readExactly(_ size: Int, from fd: Int32) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: size), offset = 0
        while offset < size {
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: offset), size - offset) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return nil }; offset += count
        }
        return bytes
    }

    private static func sendAll(_ data: [UInt8], to fd: Int32) -> Bool {
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: offset), data.count - offset) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return false }; offset += count
        }
        return true
    }
}
