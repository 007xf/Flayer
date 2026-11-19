import AppKit
import Darwin
import Foundation

/// Finds the user's QuarkFS app, which serves Quark Drive as a loopback WebDAV server, and reads its
/// credential file on demand. Nothing is stored: the credentials are read fresh whenever a request or
/// a media open needs them and are never written to disk, preferences, the Keychain or a log. They are
/// handed out only while the QuarkFS app is running and its WebDAV engine process (recorded in
/// `Runtime/WebDAV-engine.json`) is alive and lives inside the QuarkFS app bundle, so a stranger that
/// took over the port never receives them.
public struct QuarkFSBridge: Sendable {
    public static let bundleID = "com.holmes.QuarkFS"
    public static let defaultPort = 8686
    static let settingsKey = "QuarkFS.settings.v1"

    public enum Status: Equatable, Sendable {
        case notInstalled
        /// The app is there but has not written a usable credential file (QuarkFS 1.1.3 or later, opened once).
        case needsUpgrade
        /// Installed with credentials, but the app or its WebDAV engine is not running.
        case notRunning
        case available(URL)
    }

    public struct Credentials: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let username: String
        let password: String
        public var description: String { "QuarkFSBridge.Credentials(redacted)" }
        public var debugDescription: String { description }
        public var customMirror: Mirror { Mirror(self, children: []) }
    }

    /// What the system says about a process.
    public struct ProcessFacts: Sendable {
        public let startSeconds: UInt64
        public let startMicroseconds: UInt64
        public let path: String?
        public let isZombie: Bool
        public init(startSeconds: UInt64, startMicroseconds: UInt64, path: String?, isZombie: Bool = false) {
            self.startSeconds = startSeconds; self.startMicroseconds = startMicroseconds; self.path = path; self.isZombie = isZombie
        }
    }

    public let credentialsURL: URL
    public let engineRecordURL: URL
    public let settingsDomain: String
    private let installedApplication: @Sendable () -> URL?
    private let applicationRunning: @Sendable () -> Bool
    private let processFacts: @Sendable (Int32) -> ProcessFacts?
    private let readSettings: @Sendable () -> Data?
    private let cache: LookupCache

    /// The port and the "installed and set up" answer, kept for a moment: ownership is asked for at every
    /// open and lookup, and each fresh read would hit the preferences daemon and the disk.
    final class LookupCache: @unchecked Sendable {
        static let lifetime: TimeInterval = 2
        private let lock = NSLock()
        private let now: @Sendable () -> Date
        private var port: (Int, Date)?
        private var configured: (Bool, Date)?
        init(now: @escaping @Sendable () -> Date) { self.now = now }
        func port(_ compute: () -> Int) -> Int {
            lock.lock(); defer { lock.unlock() }
            if let port, now().timeIntervalSince(port.1) < Self.lifetime { return port.0 }
            let value = compute(); port = (value, now()); return value
        }
        func configured(_ compute: () -> Bool) -> Bool {
            lock.lock(); defer { lock.unlock() }
            if let configured, now().timeIntervalSince(configured.1) < Self.lifetime { return configured.0 }
            let value = compute(); configured = (value, now()); return value
        }
        func reset() { lock.lock(); port = nil; configured = nil; lock.unlock() }
    }

    /// `engineRecordURL` defaults to the `Runtime` folder next to the credential file.
    public init(credentialsURL: URL = QuarkFSBridge.defaultCredentialsURL,
                engineRecordURL: URL? = nil,
                settingsDomain: String = QuarkFSBridge.bundleID,
                installedApplication: @escaping @Sendable () -> URL? = {
                    NSWorkspace.shared.urlForApplication(withBundleIdentifier: QuarkFSBridge.bundleID)
                },
                applicationRunning: @escaping @Sendable () -> Bool = {
                    !NSRunningApplication.runningApplications(withBundleIdentifier: QuarkFSBridge.bundleID).isEmpty
                },
                processFacts: @escaping @Sendable (Int32) -> ProcessFacts? = QuarkFSBridge.systemProcessFacts,
                readSettings: (@Sendable () -> Data?)? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.credentialsURL = credentialsURL
        self.engineRecordURL = engineRecordURL ?? credentialsURL.deletingLastPathComponent().appendingPathComponent("Runtime/WebDAV-engine.json")
        self.settingsDomain = settingsDomain
        self.installedApplication = installedApplication; self.applicationRunning = applicationRunning; self.processFacts = processFacts
        self.readSettings = readSettings ?? { Self.readSettings(domain: settingsDomain) }
        self.cache = LookupCache(now: now)
    }

    /// Forgets the cached port and setup state (when the drive row is selected, retried or resolved).
    public func refresh() { cache.reset() }

    /// Installed and with a valid credential file: the only state in which the provider claims its port.
    var isConfigured: Bool {
        cache.configured { installedApplication() != nil && credentialFile() != nil }
    }

    private static func readSettings(domain: String) -> Data? {
        CFPreferencesAppSynchronize(domain as CFString)
        let value = CFPreferencesCopyAppValue(settingsKey as CFString, domain as CFString)
        if let raw = value as? Data { return raw }
        if let text = value as? String { return Data(text.utf8) }
        return nil
    }

    public static var defaultCredentialsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.holmes.QuarkFS/WebDAV-Credentials.json")
    }

    public func status() -> Status {
        guard installedApplication() != nil else { return .notInstalled }
        guard credentialFile() != nil else { return .needsUpgrade }
        return isRunning ? .available(baseURL) : .notRunning
    }

    /// Always http://127.0.0.1:<port>/.
    public var baseURL: URL { URL(string: "http://127.0.0.1:\(port)/")! }

    /// `infusePort` of the app's settings (JSON in the `QuarkFS.settings.v1` preference); 8686 unless
    /// the value is an integer from 1024 to 65535.
    public var port: Int { cache.port(readPort) }

    private func readPort() -> Int {
        guard let data = readSettings(), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let number = object["infusePort"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == Double(number.intValue), (1024...65535).contains(number.intValue) else { return Self.defaultPort }
        return number.intValue
    }

    // MARK: Liveness

    /// The app is running and its recorded WebDAV engine is alive, started when recorded, and executes
    /// from inside the QuarkFS app bundle.
    public var isRunning: Bool { applicationRunning() && engineIsAlive() }

    func engineIsAlive() -> Bool {
        guard let bundle = installedApplication()?.resolvingSymlinksInPath().standardizedFileURL,
              let data = Self.readPrivateFile(engineRecordURL, limit: 4096),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pid = (object["pid"] as? NSNumber)?.int32Value, pid > 1,
              let seconds = (object["startSeconds"] as? NSNumber)?.uint64Value,
              let microseconds = (object["startMicroseconds"] as? NSNumber)?.uint64Value,
              let facts = processFacts(pid), !facts.isZombie,
              facts.startSeconds == seconds, facts.startMicroseconds == microseconds,
              let path = facts.path else { return false }
        let executable = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        return executable.hasPrefix(bundle.path + "/")
    }

    public static func systemProcessFacts(_ pid: Int32) -> ProcessFacts? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return ProcessFacts(startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec,
                            path: length > 0 ? String(cString: buffer) : nil, isZombie: info.pbi_status == UInt32(SZOMB))
    }

    // MARK: Credentials

    /// The credentials, only while QuarkFS and its engine are running.
    public func credentials() -> Credentials? { isRunning ? credentialFile() : nil }

    /// The credential file's content when it is a regular file (not a symlink) owned by this user with
    /// no group or other permission bits, a plain user name and a long enough random password.
    func credentialFile() -> Credentials? {
        guard let data = Self.readPrivateFile(credentialsURL, limit: 4096),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let user = object["username"] as? String, let password = object["password"] as? String,
              Self.isPlain(user), user.utf8.count <= 128, Self.isPlain(password), (32...256).contains(password.utf8.count) else { return nil }
        return Credentials(username: user, password: password)
    }

    /// A regular file (not a symlink) owned by this user, readable by nobody else, of 1...limit bytes.
    static func readPrivateFile(_ url: URL, limit: Int) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              (info.st_mode & 0o077) == 0, info.st_size > 0, info.st_size <= limit else { return nil }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        guard read(fd, &bytes, bytes.count) == bytes.count else { return nil }
        return Data(bytes)
    }

    private static func isPlain(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 95 || $0 == 45 }
    }

    // MARK: Errors

    static func notRunningError() -> FlayerError {
        FlayerError(category: .network, message: FL("QuarkFS 没有运行"), detail: "quarkfs.notRunning", recoveries: [.retry])
    }
    static func needsUpgradeError() -> FlayerError {
        FlayerError(category: .unsupportedFormat, message: FL("需要 QuarkFS 1.1.3 或更高版本，并且至少打开过一次。"), detail: "quarkfs.needsUpgrade")
    }
    static func notInstalledError() -> FlayerError {
        FlayerError(category: .fileNotFound, message: FL("没有安装 QuarkFS"), detail: "quarkfs.notInstalled")
    }

    // MARK: Provider

    /// The registered provider for this bridge. `starter` launches QuarkFS in the background when needed.
    public func provider(starter: QuarkFSStarter? = nil) -> WebDAVDriveProvider {
        let bridge = self
        let starter = starter ?? QuarkFSStarter(bridge: self)
        return WebDAVDriveProvider(
            id: "quarkfs", displayName: FL("夸克网盘（QuarkFS）"), baseURL: { bridge.baseURL },
            credentials: { bridge.credentials().map { .init(username: $0.username, password: $0.password) } },
            availability: { bridge.status() == .notInstalled ? .hidden : .ready },
            footnote: FL("夸克拒绝通过此接口读取超大文件（错误码 23018）。"),
            preparingNote: { bridge.status() == .notInstalled || bridge.isRunning ? nil : FL("正在启动 QuarkFS…") },
            prepare: { probe in bridge.refresh(); try await starter.ensureReady(probe: probe) },
            owning: { bridge.isConfigured },
            issue: { error in
                switch error.detail {
                case "quarkfs.notRunning": return .init(message: FL("QuarkFS 没有运行"), openApplicationBundleID: Self.bundleID)
                case "quarkfs.needsUpgrade": return .init(message: error.message, openApplicationBundleID: Self.bundleID)
                case "quarkfs.notInstalled": return .init(message: error.message)
                default: break
                }
                switch error.category {
                case .network: return .init(message: FL("QuarkFS 没有运行"), openApplicationBundleID: Self.bundleID)
                case .permissionDenied: return .init(message: FL("QuarkFS 拒绝了访问，请重启 QuarkFS 后重试。"), openApplicationBundleID: Self.bundleID)
                default: return nil
                }
            })
    }
}

/// Starts QuarkFS in the background (no window comes forward, Flayer keeps focus) and waits until its
/// WebDAV engine answers. Concurrent callers share one launch. Flayer never quits QuarkFS.
public final class QuarkFSStarter: @unchecked Sendable {
    public static let timeout: TimeInterval = 20
    public static let interval: TimeInterval = 0.5

    private let bridge: QuarkFSBridge
    private let launch: @Sendable () async -> Void
    private let timeout: TimeInterval
    private let interval: TimeInterval
    private let lock = NSLock()
    private var inFlight: Task<Void, Error>?
    private var waiters = 0
    private var launchedWithoutCredentials = false

    public init(bridge: QuarkFSBridge,
                launch: @escaping @Sendable () async -> Void = QuarkFSStarter.launchInBackground,
                timeout: TimeInterval = QuarkFSStarter.timeout, interval: TimeInterval = QuarkFSStarter.interval) {
        self.bridge = bridge; self.launch = launch; self.timeout = timeout; self.interval = interval
    }

    /// Opens the app hidden and without activating it, and without adding it to the recent items.
    public static func launchInBackground() async {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: QuarkFSBridge.bundleID) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false; configuration.hides = true; configuration.addsToRecentItems = false
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    /// Returns at once when QuarkFS is running. Otherwise launches it and polls the liveness check plus
    /// `probe` (one authenticated request) until both succeed or the time is up. A missing credential
    /// file (QuarkFS before 1.1.3, or never opened) triggers one launch per Flayer run.
    public func ensureReady(probe: @escaping @Sendable () async throws -> Void) async throws {
        switch bridge.status() {
        case .notInstalled: throw QuarkFSBridge.notInstalledError()
        case .available: return
        case .needsUpgrade:
            lock.lock()
            let again = launchedWithoutCredentials
            launchedWithoutCredentials = true
            lock.unlock()
            if again { throw QuarkFSBridge.needsUpgradeError() }
        case .notRunning: break
        }
        let (task, id) = join(probe)
        try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { self.leave(id) })
    }

    private var generation = 0

    private func join(_ probe: @escaping @Sendable () async throws -> Void) -> (Task<Void, Error>, Int) {
        lock.lock(); defer { lock.unlock() }
        if let inFlight { waiters += 1; return (inFlight, generation) }
        generation += 1
        let id = generation
        let task = Task { [self] in
            defer { finish(id) }
            try await run(probe)
        }
        inFlight = task; waiters = 1
        return (task, id)
    }

    private func finish(_ id: Int) {
        lock.lock(); if generation == id { inFlight = nil; waiters = 0 }; lock.unlock()
    }

    private func leave(_ id: Int) {
        lock.lock()
        guard generation == id else { lock.unlock(); return }
        waiters -= 1
        let task = waiters <= 0 ? inFlight : nil
        if task != nil { inFlight = nil; waiters = 0 }
        lock.unlock()
        task?.cancel()
    }

    private func run(_ probe: @Sendable () async throws -> Void) async throws {
        await launch()
        let deadline = Date().addingTimeInterval(timeout)
        var last: Error?
        while true {
            try Task.checkCancellation()
            if case .available = bridge.status() {
                do { try await probe(); return }
                catch is CancellationError { throw CancellationError() }
                catch { last = error }
            }
            guard Date() < deadline else { break }
            try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
        if bridge.status() == .needsUpgrade { throw QuarkFSBridge.needsUpgradeError() }
        if let denied = last as? FlayerError, denied.category == .permissionDenied { throw denied }
        throw QuarkFSBridge.notRunningError()
    }
}
