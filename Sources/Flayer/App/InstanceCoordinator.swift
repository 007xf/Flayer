import AppKit
import Foundation

/// Single-instance coordination. When `GeneralSettings.singleInstance` is enabled and
/// another Flayer is already running, OSS file-open requests are forwarded to it
/// (distributed notification) and this process exits — mirroring the classic behavior.
@MainActor
public final class InstanceCoordinator {
    public static let shared = InstanceCoordinator()

    public static let openRequestNotification = Notification.Name("app.flayer.openRequest")

    /// The PID file of the instance that receives forwarded launches.
    var lockURL: URL
    /// Private hand-over files for forwarded command lines that carry request headers.
    var forwardDirectory: URL
    private var observer: NSObjectProtocol?
    private var forwardedURLs: [URL] = []
    private var acquired = false

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Flayer", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        lockURL = base.appendingPathComponent("instance.lock")
        forwardDirectory = base.appendingPathComponent("forward", isDirectory: true)
    }

    /// Returns true when this process owns the instance lock / is the only instance. The first
    /// instance records its PID even when single-instance is off, so a later /current finds it.
    public func acquire(singleInstance: Bool) -> Bool {
        if let existing = readPID(), existing != getpid(), processAlive(existing) {
            guard !singleInstance else { return false }
            acquired = true
            return true
        }
        // Hand-over files only the previous lock owner could have read; removed before the lock
        // names this process, so a launch forwarded to it from now on is not deleted unread.
        removeForwardPayloads()
        try? "\(getpid())".data(using: .utf8)?.write(to: lockURL, options: .atomic)
        acquired = true
        return true
    }

    /// Forwards this launch to the running instance before quitting: the command line and the
    /// directory it was typed in, so the receiver parses it exactly as this process did (playlist
    /// expansion, /sort, /randomize, relative paths). `urls` stays for receivers that predate it.
    /// It is addressed to the lock owner: other instances (/new, or single-instance off) ignore it.
    public func forwardToRunningInstance(arguments: [String], directory: String, urls: [URL]) {
        guard let userInfo = forwardUserInfo(arguments: arguments, directory: directory, urls: urls, target: readPID()) else { return }
        DistributedNotificationCenter.default().postNotificationName(
            Self.openRequestNotification,
            object: nil,
            userInfo: userInfo,
            deliverImmediately: true
        )
    }

    /// What a forwarded launch broadcasts. A command line with /headers=, /user_agent= or /referer=
    /// goes through a private file instead and only its id is broadcast, because every process in
    /// the session can observe distributed notifications. Nil when that file cannot be written.
    /// `target` is the process meant to open it.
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

    /// Set by the Flayer frontend so launches forwarded from a second process go through
    /// its coordinator rather than the classic AppState player.
    public var openHandler: (@MainActor (LaunchOptions) -> Void)?

    /// Installs the receiver for forwarded open requests.
    public func installReceiver(app: AppState) {
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Self.openRequestNotification,
            object: nil,
            queue: .main
        ) { [weak app] notification in
            let userInfo = notification.userInfo
            Task { @MainActor in
                InstanceCoordinator.shared.receive(userInfo) { app?.handleLaunchOptions($0) }
            }
        }
    }

    /// Handles one forwarded launch: the Flayer frontend's handler when installed, otherwise the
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

    public func release() {
        if let observer { DistributedNotificationCenter.default.removeObserver(observer) }
        observer = nil
        if acquired, readPID() == getpid() {
            try? FileManager.default.removeItem(at: lockURL)
            removeForwardPayloads()
        }
        acquired = false
    }

    private static func carriesRequestDetails(_ argument: String) -> Bool {
        let lower = argument.lowercased()
        return ["/headers", "/user_agent", "/referer"].contains { lower.hasPrefix($0 + "=") || lower.hasPrefix($0 + ":") }
    }

    /// Writes the payload to `<forward>/<uuid>.json`, readable by this user only (0700 folder, 0600 file).
    private func writeForwardPayload(arguments: [String], directory: String) -> String? {
        let fm = FileManager.default
        guard (try? fm.createDirectory(at: forwardDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil,
              (try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: forwardDirectory.path)) != nil,
              let data = try? JSONSerialization.data(withJSONObject: ["arguments": arguments, "directory": directory]) else { return nil }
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
        guard let uuid = UUID(uuidString: id) else { return nil }
        let path = forwardDirectory.appendingPathComponent(uuid.uuidString + ".json").path
        defer { unlink(path); removeStaleForwardPayloads() }
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              info.st_size <= 1 << 20, abs(Date().timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec)) <= 30,
              let data = try? handle.readToEnd(),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arguments = object["arguments"] as? [String] else { return nil }
        return (arguments, object["directory"] as? String)
    }

    /// Hand-over files nobody picked up (the receiver quit first) do not outlive their 30 seconds.
    private func removeStaleForwardPayloads() { removeForwardPayloads(olderThan: 30) }

    /// The lock owner starting or quitting: no pending hand-over can still be read.
    func removeForwardPayloads(olderThan age: TimeInterval = 0) {
        let items = (try? FileManager.default.contentsOfDirectory(at: forwardDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for item in items where item.pathExtension == "json" {
            let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(modified) >= age { try? FileManager.default.removeItem(at: item) }
        }
    }

    private func readPID() -> pid_t? {
        guard let data = try? Data(contentsOf: lockURL), let text = String(data: data, encoding: .utf8) else { return nil }
        return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func processAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }
}
