import Darwin
import Foundation

/// Finds the user's QuarkFS app, which serves Quark Drive as a loopback WebDAV server, and connects
/// to both QuarkFS 1.1.3+ (authenticated, verified via `WebDAV-Credentials.json` and
/// `Runtime/WebDAV-engine.json`) and pre-1.1.3 versions (unauthenticated). Both paths verify TCP
/// listener ownership inside the installed QuarkFS bundle via libproc. Nothing is stored: credentials are read
/// fresh on demand, never written to disk, preferences, the Keychain or a log, and never sent to a
/// legacy or unknown listener. A 1.1.3+ installation is never downgraded to the unauthenticated path.
public struct QuarkFSBridge: Sendable {
    public static let bundleID = "com.holmes.QuarkFS"
    public static let defaultPort = 8686
    static let settingsKey = "QuarkFS.settings.v1"

    public enum Status: Equatable, Sendable {
        case notInstalled
        /// QuarkFS 1.1.3+ has not created a usable credential file yet (never opened / not signed in / malformed file).
        case needsSetup
        /// Installed, but the app (or for 1.1.3+, its recorded WebDAV engine) is not running.
        case notRunning
        /// Installed and running, but nothing is listening on its WebDAV port.
        case webDAVStopped
        /// Installed and running, and the WebDAV listener could not be attributed to the installed bundle.
        case portTaken
        /// QuarkFS 1.1.3+ is running with valid credentials and its recorded engine owns the loopback listener.
        case available(URL)
        /// Pre-1.1.3 QuarkFS is running without credentials and a process inside its bundle is listening on 127.0.0.1:<port>.
        case availableLegacy(URL)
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

    /// A local TCP listener on the QuarkFS WebDAV port.
    public struct LoopbackListener: Equatable, Sendable {
        public let pid: Int32
        public let path: String?
        /// True when bound specifically to IPv4 loopback `127.0.0.1` (not wildcard `0.0.0.0`).
        public let loopbackOnly: Bool
        public init(pid: Int32, path: String?, loopbackOnly: Bool = true) {
            self.pid = pid; self.path = path; self.loopbackOnly = loopbackOnly
        }
    }

    enum CredentialFileState {
        case valid(Credentials)
        case missing
        case malformed
    }

    private enum ListenerMatch {
        case none
        case insideBundle
        case outsideBundle
    }

    public let credentialsURL: URL
    public let engineRecordURL: URL
    public let settingsDomain: String
    private let installedApplication: @Sendable () -> URL?
    private let installedVersion: @Sendable () -> String?
    private let applicationRunning: @Sendable () -> Bool
    private let processFacts: @Sendable (Int32) -> ProcessFacts?
    private let loopbackListeners: @Sendable (Int) -> [LoopbackListener]
    private let readSettings: @Sendable () -> Data?
    private let cache: LookupCache

    /// The port and the "installed and set up" answer, kept for a moment: ownership is asked for at every
    /// open and lookup, and each fresh read would hit the preferences daemon and the disk. Computations run
    /// outside the lock, including any calls to other cached lookups.
    final class LookupCache: @unchecked Sendable {
        static let lifetime: TimeInterval = 2
        private let lock = NSLock()
        private let now: @Sendable () -> TimeInterval
        private var generation: UInt64 = 0
        private var port: (Int, TimeInterval)?
        private var configured: (Bool, TimeInterval)?
        init(now: @escaping @Sendable () -> Date) { self.now = { now().timeIntervalSinceReferenceDate } }
        func port(_ compute: () -> Int) -> Int {
            let current = now()
            lock.lock()
            if let port, current >= port.1, current - port.1 < Self.lifetime {
                let value = port.0; lock.unlock(); return value
            }
            let gen = generation
            lock.unlock()
            let value = compute()
            let stamp = now()
            lock.lock()
            if generation == gen { port = (value, stamp) }
            lock.unlock()
            return value
        }
        func configured(_ compute: () -> Bool) -> Bool {
            let current = now()
            lock.lock()
            if let configured, current >= configured.1, current - configured.1 < Self.lifetime {
                let value = configured.0; lock.unlock(); return value
            }
            let gen = generation
            lock.unlock()
            let value = compute()
            let stamp = now()
            lock.lock()
            if generation == gen { configured = (value, stamp) }
            lock.unlock()
            return value
        }
        func reset() { lock.lock(); generation &+= 1; port = nil; configured = nil; lock.unlock() }
    }

    /// `engineRecordURL` defaults to the `Runtime` folder next to the credential file.
    public init(credentialsURL: URL = QuarkFSBridge.defaultCredentialsURL,
                engineRecordURL: URL? = nil,
                settingsDomain: String = QuarkFSBridge.bundleID,
                installedApplication: @escaping @Sendable () -> URL? = {
                    FlayerPlatformActions.applicationURL(bundleID: QuarkFSBridge.bundleID)
                },
                installedVersion: (@Sendable () -> String?)? = nil,
                applicationRunning: @escaping @Sendable () -> Bool = {
                    FlayerPlatformActions.isApplicationRunning(bundleID: QuarkFSBridge.bundleID)
                },
                processFacts: @escaping @Sendable (Int32) -> ProcessFacts? = { QuarkFSBridge.systemProcessFacts($0) },
                loopbackListeners: @escaping @Sendable (Int) -> [LoopbackListener] = { QuarkFSBridge.systemLoopbackListeners(port: $0) },
                readSettings: (@Sendable () -> Data?)? = nil,
                now: @escaping @Sendable () -> Date = { Date(timeIntervalSinceReferenceDate: ProcessInfo.processInfo.systemUptime) }) {
        self.credentialsURL = credentialsURL
        self.engineRecordURL = engineRecordURL ?? credentialsURL.deletingLastPathComponent().appendingPathComponent("Runtime/WebDAV-engine.json")
        self.settingsDomain = settingsDomain
        self.installedApplication = installedApplication
        self.installedVersion = installedVersion ?? { installedApplication().flatMap(Self.bundleShortVersion(at:)) }
        self.applicationRunning = applicationRunning
        self.processFacts = processFacts
        self.loopbackListeners = loopbackListeners
        self.readSettings = readSettings ?? { Self.readSettings(domain: settingsDomain) }
        self.cache = LookupCache(now: now)
    }

    /// Forgets the cached port and setup state (when the drive row is selected, retried or resolved).
    public func refresh() { cache.reset() }

    /// URL ownership survives QuarkFS quitting. Readiness and listener ownership are checked separately.
    var isConfigured: Bool {
        cache.configured {
            guard installedApplication() != nil else { return false }
            switch credentialFileState() {
            case .valid: return true
            case .malformed: return false
            case .missing: return !Self.isAuthenticatedVersion(installedVersion())
            }
        }
    }

    /// The installed QuarkFS `CFBundleShortVersionString`, when installed and present.
    public var version: String? {
        guard installedApplication() != nil else { return nil }
        return installedVersion()
    }

    var isAppRunning: Bool { applicationRunning() }

    /// Reads `CFBundleShortVersionString` directly from `Contents/Info.plist` so in-place upgrades are seen immediately.
    public static func bundleShortVersion(at bundleURL: URL) -> String? {
        let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let raw = plist["CFBundleShortVersionString"] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Parses a dotted numeric version (ignoring any `-…` / `+…` / whitespace suffix) into `(major, minor, patch)`.
    static func parsedVersion(_ version: String?) -> (Int, Int, Int)? {
        guard let version else { return nil }
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let core = trimmed.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "-" || $0 == "+" || $0.isWhitespace }).first.map(String.init) ?? ""
        let rawParts = core.split(separator: ".", omittingEmptySubsequences: false)
        guard !rawParts.isEmpty else { return nil }
        var parts: [Int] = []
        for part in rawParts {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(part) else { return nil }
            parts.append(n)
        }
        let major = parts[0]
        let minor = parts.count > 1 ? parts[1] : 0
        let patch = parts.count > 2 ? parts[2] : 0
        return (major, minor, patch)
    }

    static func version(_ version: String?, isAtLeast minimum: (Int, Int, Int)) -> Bool {
        guard let parsed = parsedVersion(version) else { return false }
        return parsed >= minimum
    }

    /// True when `version` parses as a dotted numeric version >= 1.1.3 (which requires WebDAV Basic auth).
    static func isAuthenticatedVersion(_ version: String?) -> Bool {
        self.version(version, isAtLeast: (1, 1, 3))
    }

    /// Show legacy help on old or unknown versions; this is not a per-file capability check.
    static func hasLargeFileLimitation(_ version: String?) -> Bool {
        !self.version(version, isAtLeast: (1, 2, 0))
    }

    private static func readSettings(domain: String) -> Data? {
        CFPreferencesAppSynchronize(domain as CFString)
        return settingsData(from: CFPreferencesCopyAppValue(settingsKey as CFString, domain as CFString))
    }

    static func settingsData(from value: Any?) -> Data? {
        if let raw = value as? Data { return raw }
        if let text = value as? String { return Data(text.utf8) }
        return nil
    }

    public static var defaultCredentialsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.holmes.QuarkFS/WebDAV-Credentials.json")
    }

    public func status() -> Status {
        readiness().status
    }

    // A cinema refresh obtains status and process identity from one listener walk.
    // Request-time authorization retains its independent, mandatory verification.
    private func readiness(requestPort: Int? = nil, captureGeneration: Bool = false)
        -> (status: Status, credentials: Credentials?, generation: String?) {
        guard let bundle = installedApplication() else { return (.notInstalled, nil, nil) }
        let credentials: Credentials?
        switch credentialFileState() {
        case .valid(let value):
            credentials = value
        case .malformed:
            return (.needsSetup, nil, nil)
        case .missing:
            if Self.isAuthenticatedVersion(installedVersion()) {
                if applicationRunning(),
                   Self.listenerMatch(loopbackListeners(requestPort ?? port), bundlePrefix: Self.bundlePrefix(bundle)) == .outsideBundle {
                    return (.portTaken, nil, nil)
                }
                return (.needsSetup, nil, nil)
            }
            credentials = nil
        }

        guard applicationRunning() else {
            // A stopped helper is startable only when its port is not occupied by a foreign listener.
            if captureGeneration,
               Self.listenerMatch(loopbackListeners(requestPort ?? port), bundlePrefix: Self.bundlePrefix(bundle)) == .outsideBundle {
                return (.portTaken, nil, nil)
            }
            return (.notRunning, nil, nil)
        }
        let port = requestPort ?? self.port
        let listeners = loopbackListeners(port)
        let bundlePrefix = Self.bundlePrefix(bundle)
        switch Self.listenerMatch(listeners, bundlePrefix: bundlePrefix) {
        case .outsideBundle: return (.portTaken, nil, nil)
        case .none: return (.webDAVStopped, nil, nil)
        case .insideBundle:
            guard let credentials else {
                var generation: String?
                if captureGeneration, listeners.count == 1, let listener = listeners.first,
                   let facts = processFacts(listener.pid), !facts.isZombie, facts.path == listener.path {
                    generation = "legacy:\(listener.pid):\(facts.startSeconds):\(facts.startMicroseconds)"
                }
                return (.availableLegacy(Self.baseURL(port: port)), nil, generation)
            }
            guard let engine = verifiedEngine(bundlePrefix: bundlePrefix),
                  listeners.contains(where: { $0.loopbackOnly && $0.pid == engine.pid }) else {
                return (.notRunning, nil, nil)
            }
            let generation = captureGeneration ? "\(engine.pid):\(engine.seconds):\(engine.micros)" : nil
            return (.available(Self.baseURL(port: port)), credentials, generation)
        }
    }

    /// Always http://127.0.0.1:<port>/.
    public var baseURL: URL { Self.baseURL(port: port) }

    private static func baseURL(port: Int) -> URL { URL(string: "http://127.0.0.1:\(port)/")! }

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

    /// True when QuarkFS is usable right now (either 1.1.3+ authenticated or pre-1.1.3 legacy).
    public var isRunning: Bool {
        switch status() {
        case .available, .availableLegacy: return true
        default: return false
        }
    }

    /// Passive readiness classification for library scans: never launches QuarkFS or prompts.
    func passiveScanNotReadyReason() -> RemoteDriveScanReason? {
        switch status() {
        case .available, .availableLegacy: return nil
        case .needsSetup: return .signInNeeded
        case .notRunning, .webDAVStopped, .portTaken, .notInstalled: return .notRunning
        }
    }

    /// Checks the record against a live process inside the installed bundle, including its start time.
    private func verifiedEngine(bundlePrefix: String) -> (pid: Int32, seconds: UInt64, micros: UInt64)? {
        guard let data = Self.readPrivateFile(engineRecordURL, limit: 4096),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pid = (object["pid"] as? NSNumber)?.int32Value, pid > 1,
              let seconds = (object["startSeconds"] as? NSNumber)?.uint64Value,
              let microseconds = (object["startMicroseconds"] as? NSNumber)?.uint64Value,
              let facts = processFacts(pid), !facts.isZombie,
              facts.startSeconds == seconds, facts.startMicroseconds == microseconds,
              let path = facts.path, !path.isEmpty else { return nil }
        let executable = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        return executable.hasPrefix(bundlePrefix) ? (pid, seconds, microseconds) : nil
    }

    /// rclone can issue the same DAV validators for different files with the same path, time and size.
    /// Namespace cached bytes by a live helper, never by a password, account, or signed URL. This check
    /// is for cache validity only: every request still goes through the full listener / credential checks.
    private func cacheGenerationID() -> String? {
        guard let bundle = installedApplication() else { return nil }
        let prefix = Self.bundlePrefix(bundle)
        if let engine = verifiedEngine(bundlePrefix: prefix) {
            return "\(engine.pid):\(engine.seconds):\(engine.micros)"
        }
        // Old installations without a process record can only use an unambiguous, in-bundle listener.
        guard !Self.isAuthenticatedVersion(installedVersion()), case .missing = credentialFileState() else { return nil }
        let listeners = loopbackListeners(port)
        guard listeners.count == 1, let listener = listeners.first,
              Self.listenerMatch(listeners, bundlePrefix: prefix) == .insideBundle,
              let facts = processFacts(listener.pid), !facts.isZombie, facts.path == listener.path else { return nil }
        return "legacy:\(listener.pid):\(facts.startSeconds):\(facts.startMicroseconds)"
    }

    private static func bundlePrefix(_ bundle: URL) -> String {
        bundle.resolvingSymlinksInPath().standardizedFileURL.path + "/"
    }

    private static func listenerMatch(_ listeners: [LoopbackListener], bundlePrefix: String) -> ListenerMatch {
        guard !listeners.isEmpty else { return .none }
        let specific = listeners.filter(\.loopbackOnly)
        guard !specific.isEmpty else { return .outsideBundle }
        let allInside = specific.allSatisfy { listener in
            guard let rawPath = listener.path, !rawPath.isEmpty else { return false }
            let executable = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL.path
            return executable.hasPrefix(bundlePrefix)
        }
        return allInside ? .insideBundle : .outsideBundle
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

    /// Finds local processes with a TCP socket in `LISTEN` state on IPv4 `127.0.0.1:<port>` (or wildcard `0.0.0.0:<port>`).
    public static func systemLoopbackListeners(port: Int) -> [LoopbackListener] {
        guard (1...65535).contains(port) else { return [] }
        let estimated = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard estimated > 0 else { return [] }
        let capacity = Int(estimated) / MemoryLayout<pid_t>.size + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return [] }
        let pidCount = min(pids.count, Int(bytes) / MemoryLayout<pid_t>.size)
        let targetPort = UInt16(port)
        let loopbackV4 = UInt32(INADDR_LOOPBACK).bigEndian
        var results: [LoopbackListener] = []
        var seen = Set<pid_t>()

        for pid in pids[..<pidCount] where pid > 1 && seen.insert(pid).inserted {
            let fdEstimated = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard fdEstimated > 0 else { continue }
            let fdCapacity = Int(fdEstimated) / MemoryLayout<proc_fdinfo>.size + 16
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: fdCapacity)
            let fdBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * MemoryLayout<proc_fdinfo>.size))
            guard fdBytes > 0 else { continue }
            let fdCount = min(fds.count, Int(fdBytes) / MemoryLayout<proc_fdinfo>.size)

            var matchedLoopbackOnly: Bool?
            for fd in fds[..<fdCount] where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var socketInfo = socket_fdinfo()
                let size = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &socketInfo, size) == size else { continue }
                guard socketInfo.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
                let tcp = socketInfo.psi.soi_proto.pri_tcp
                guard tcp.tcpsi_state == Int32(TSI_S_LISTEN) else { continue }
                let localPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
                guard localPort == targetPort else { continue }
                guard (tcp.tcpsi_ini.insi_vflag & UInt8(INI_IPV4)) != 0 else { continue }
                let address = tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr
                if address == loopbackV4 {
                    matchedLoopbackOnly = true
                    break
                } else if address == 0 {
                    matchedLoopbackOnly = matchedLoopbackOnly ?? false
                }
            }

            if let loopbackOnly = matchedLoopbackOnly, let facts = systemProcessFacts(pid), !facts.isZombie {
                results.append(LoopbackListener(pid: pid, path: facts.path, loopbackOnly: loopbackOnly))
            }
        }
        return results
    }

    // MARK: Credentials

    /// The 1.1.3+ credentials, only when the recorded engine owns the configured loopback listener.
    public func credentials() -> Credentials? { readiness().credentials }

    private func credentials(forRequest url: URL) throws -> WebDAVDriveProvider.Credentials? {
        let port = self.port
        guard WebDAVClient.isInside(url, base: Self.baseURL(port: port)) else { throw WebDAVClient.outside() }
        let result = readiness(requestPort: port)
        switch result.status {
        case .available: return result.credentials.map { .init(username: $0.username, password: $0.password) }
        case .availableLegacy: return nil
        case .notInstalled: throw Self.notInstalledError()
        case .notRunning: throw notRunningError()
        case .needsSetup: throw needsSetupError()
        case .webDAVStopped: throw webDAVStoppedError()
        case .portTaken: throw portTakenError(port: port)
        }
    }

    func credentialFileState() -> CredentialFileState {
        if let creds = credentialFile() { return .valid(creds) }
        var st = stat()
        if lstat(credentialsURL.path, &st) != 0, (errno == ENOENT || errno == ENOTDIR) { return .missing }
        return .malformed
    }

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
        // Refuse non-regular files after opening without waiting for a FIFO writer.
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              (info.st_mode & 0o077) == 0, info.st_size > 0, info.st_size <= limit else { return nil }
        let size = Int(info.st_size)
        guard let bytes = readExactly(size, using: { Darwin.read(fd, $0.baseAddress, $0.count) }) else { return nil }
        // Never accept a truncated or growing record as if it were complete.
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_size == info.st_size, after.st_mode == info.st_mode,
              after.st_uid == info.st_uid, after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { return nil }
        return bytes
    }

    static func readExactly(_ size: Int, using read: (UnsafeMutableRawBufferPointer) -> Int) -> Data? {
        guard size > 0 else { return nil }
        var data = Data(count: size)
        let complete = data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Bool in
            var offset = 0, interrupts = 0
            while offset < size {
                let next = read(UnsafeMutableRawBufferPointer(rebasing: buffer[offset...]))
                if next < 0, errno == EINTR, interrupts < 4 { interrupts += 1; continue }
                guard next > 0, next <= size - offset else { return false }
                offset += next
            }
            return true
        }
        return complete ? data : nil

    }

    private static func isPlain(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 95 || $0 == 45 }
    }

    // MARK: Errors

    func notRunningError() -> FlayerError {
        let message = version.map { FL("QuarkFS \($0) 没有运行，请打开 QuarkFS 后重试。") }
            ?? FL("QuarkFS 没有运行，请打开 QuarkFS 后重试。")
        return FlayerError(category: .network, message: message, detail: "quarkfs.notRunning", recoveries: [.retry])
    }
    func webDAVStoppedError() -> FlayerError {
        let message = version.map { FL("QuarkFS \($0) 正在运行，但本机 WebDAV 服务未开启。请打开 QuarkFS 并启动连接后重试。") }
            ?? FL("QuarkFS 正在运行，但本机 WebDAV 服务未开启。请打开 QuarkFS 并启动连接后重试。")
        return FlayerError(category: .network, message: message, detail: "quarkfs.webDAVStopped", recoveries: [.retry])
    }
    func portTakenError(port: Int? = nil) -> FlayerError {
        let port = port ?? self.port
        return FlayerError(category: .network,
                           message: FL("本机端口 \(port) 被已安装的 QuarkFS 应用之外的程序占用。请在 QuarkFS 中更换端口或关闭该程序后重试。"),
                           detail: "quarkfs.portTaken", recoveries: [.retry])
    }
    func needsSetupError() -> FlayerError {
        let message = version.map { FL("QuarkFS \($0) 尚未初始化本机 WebDAV 连接，请先打开 QuarkFS 并登录夸克账号后重试。") }
            ?? FL("QuarkFS 尚未初始化本机 WebDAV 连接，请先打开 QuarkFS 并登录夸克账号后重试。")
        return FlayerError(category: .unsupportedFormat, message: message, detail: "quarkfs.needsSetup", recoveries: [.retry])
    }
    static func notInstalledError() -> FlayerError {
        FlayerError(category: .fileNotFound, message: FL("没有安装 QuarkFS"), detail: "quarkfs.notInstalled")
    }
    static var limitationFootnote: String {
        FL("说明：如果 QuarkFS 运行记录中本次请求的错误码为 23018，表示夸克限制了这次下载的文件大小。")
    }

    // The caller must have verified this first-hop request through the bridge's request-time
    // credentials check. A local 403 describes only this GET, not a particular upstream error.
    private static let readRefusalDetail = "QuarkFS WebDAV GET · HTTP 403"

    typealias ReadScope = @Sendable (URL) -> Bool

    static func readRefusal(for request: URLRequest, status: Int) -> FlayerError? {
        guard status == 403, request.httpMethod == "GET",
              let url = request.url, url.scheme == "http", url.host == "127.0.0.1",
              let port = url.port, (1...65535).contains(port), url.user == nil, url.password == nil,
              let authorization = request.value(forHTTPHeaderField: "Authorization"),
              authorization.hasPrefix("Basic "), authorization.count > 6 else { return nil }
        return deniedReadError
    }

    static var deniedReadError: FlayerError {
        FlayerError(category: .permissionDenied,
                    message: FL("QuarkFS 拒绝了这次读取（HTTP 403）。请在 QuarkFS 中检查登录状态和运行记录。"),
                    detail: readRefusalDetail)
    }

    static func isReadRefusal(_ error: Error) -> Bool {
        guard let error = error as? FlayerError else { return false }
        return error.category == .permissionDenied && error.detail == readRefusalDetail
    }

    // MARK: Provider

    /// The registered provider for this bridge. `starter` launches QuarkFS in the background when needed.
    public func provider(starter: QuarkFSStarter? = nil) -> WebDAVDriveProvider {
        let bridge = self
        let starter = starter ?? QuarkFSStarter(bridge: self)
        var provider = WebDAVDriveProvider(
            id: "quarkfs", displayName: FL("夸克网盘（QuarkFS）"), baseURL: { bridge.baseURL },
            requestCredentials: { try bridge.credentials(forRequest: $0) },
            availability: { bridge.installedApplication() == nil ? .hidden : .ready },
            footnote: {
                switch bridge.status() {
                case .available, .availableLegacy:
                    return Self.hasLargeFileLimitation(bridge.version) ? Self.limitationFootnote : nil
                case .notInstalled, .needsSetup, .notRunning, .webDAVStopped, .portTaken: return nil
                }
            },
            preparingNote: {
                switch bridge.status() {
                case .notRunning: return FL("正在启动 QuarkFS…")
                case .needsSetup: return bridge.isAppRunning ? nil : FL("正在启动 QuarkFS…")
                case .notInstalled, .webDAVStopped, .portTaken, .available, .availableLegacy: return nil
                }
            },
            prepare: { probe in
                bridge.refresh()
                try await starter.ensureReady(probe: probe)
                bridge.refresh()
            },
            owning: { bridge.isConfigured },
            issue: { error in
                if DriveFileBodyFailure.isBodyFailure(error) { return nil }
                if Self.isReadRefusal(error) {
                    return .init(message: error.message, openApplicationBundleID: Self.bundleID)
                }
                switch error.detail {
                case "quarkfs.notRunning", "quarkfs.webDAVStopped", "quarkfs.portTaken", "quarkfs.needsSetup":
                    return .init(message: error.message, openApplicationBundleID: Self.bundleID)
                case "quarkfs.notInstalled":
                    return .init(message: error.message)
                default: break
                }
                switch error.category {
                case .network:
                    switch bridge.status() {
                    case .portTaken: return .init(message: bridge.portTakenError().message, openApplicationBundleID: Self.bundleID)
                    case .webDAVStopped: return .init(message: bridge.webDAVStoppedError().message, openApplicationBundleID: Self.bundleID)
                    case .needsSetup: return .init(message: bridge.needsSetupError().message, openApplicationBundleID: Self.bundleID)
                    case .notInstalled: return .init(message: Self.notInstalledError().message)
                    case .available, .availableLegacy: return nil // Keep the upstream network error.
                    case .notRunning:
                        return .init(message: bridge.notRunningError().message, openApplicationBundleID: Self.bundleID)
                    }
                case .permissionDenied:
                    return .init(message: FL("QuarkFS 拒绝了访问，请重启 QuarkFS 后重试。"), openApplicationBundleID: Self.bundleID)
                default: return nil
                }
            },
            isQuarkFS: true,
            quarkFSVersion: { bridge.version },
            isReadyPassively: { bridge.isRunning },
            passiveScanReadiness: { bridge.passiveScanNotReadyReason() })
        provider.resetForExplicitBrowserRetry = { bridge.refresh() }
        provider.quarkFSGeneration = { bridge.cacheGenerationID() }
        provider.passiveQuarkSnapshot = {
            let value = bridge.readiness(captureGeneration: true)
            return (value.status, value.generation)
        }
        return provider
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
    private var inFlight: Task<Void, Never>?
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var launchedWithoutCredentials = false

    public init(bridge: QuarkFSBridge,
                launch: @escaping @Sendable () async -> Void = QuarkFSStarter.launchInBackground,
                timeout: TimeInterval = QuarkFSStarter.timeout, interval: TimeInterval = QuarkFSStarter.interval) {
        self.bridge = bridge; self.launch = launch; self.timeout = timeout; self.interval = interval
    }

    /// Opens the app hidden and without activating it, and without adding it to the recent items.
    public static func launchInBackground() async {
        await FlayerPlatformActions.launchApplicationInBackground(bundleID: QuarkFSBridge.bundleID)
    }

    /// Returns at once when QuarkFS is reachable (1.1.3+ or legacy). Refuses immediately when the port is
    /// held by another program. Otherwise starts QuarkFS if needed and polls readiness, including while
    /// an already-running app is still starting WebDAV.
    /// A 1.1.3+ installation with no credential file triggers at most one background launch per Flayer run.
    public func ensureReady(probe: @escaping @Sendable () async throws -> Void) async throws {
        try Task.checkCancellation()
        let status = bridge.status()
        switch status {
        case .notInstalled: throw QuarkFSBridge.notInstalledError()
        case .available, .availableLegacy: return
        case .portTaken: throw bridge.portTakenError()
        case .notRunning, .webDAVStopped, .needsSetup: break
        }
        let id = UUID()
        let setupRunning = status == .needsSetup && bridge.isAppRunning
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                join(id, continuation, probe: probe, status: status, setupRunning: setupRunning)
            }
        } onCancel: { self.leave(id) }
        try Task.checkCancellation()
    }

    private var generation = 0

    /// Register atomically with the first-run launch budget. A second caller may observe the
    /// app running before the first caller's launch has created credentials; share that attempt.
    private func join(_ id: UUID, _ waiter: CheckedContinuation<Void, Error>,
                      probe: @escaping @Sendable () async throws -> Void,
                      status: QuarkFSBridge.Status, setupRunning: Bool) {
        lock.lock()
        guard !Task.isCancelled else {
            lock.unlock(); waiter.resume(throwing: CancellationError()); return
        }
        if inFlight != nil {
            waiters[id] = waiter
            lock.unlock(); return
        }
        if status == .needsSetup {
            guard !setupRunning && !launchedWithoutCredentials else {
                lock.unlock(); waiter.resume(throwing: bridge.needsSetupError()); return
            }
            launchedWithoutCredentials = true
        }
        generation &+= 1
        let ticket = generation
        waiters[id] = waiter
        inFlight = Task { [self] in
            do {
                try Task.checkCancellation()
                try await run(probe, allowLaunch: status != .webDAVStopped)
                finish(ticket, .success(()))
            } catch { finish(ticket, .failure(error)) }
        }
        lock.unlock()
    }

    private func finish(_ ticket: Int, _ result: Result<Void, Error>) {
        lock.lock()
        guard ticket == generation else { lock.unlock(); return }
        let pending = waiters
        inFlight = nil; waiters.removeAll()
        lock.unlock()
        for waiter in pending.values { waiter.resume(with: result) }
    }

    private func leave(_ id: UUID) {
        lock.lock()
        guard let waiter = waiters.removeValue(forKey: id) else { lock.unlock(); return }
        let task = waiters.isEmpty ? inFlight : nil
        if task != nil { inFlight = nil; generation &+= 1 }
        lock.unlock()
        task?.cancel()
        waiter.resume(throwing: CancellationError())
    }

    private func run(_ probe: @Sendable () async throws -> Void, allowLaunch: Bool) async throws {
        if allowLaunch, !bridge.isAppRunning { await launch() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))
        var last: Error?
        while true {
            try Task.checkCancellation()
            bridge.refresh()
            switch bridge.status() {
            case .available, .availableLegacy:
                do { try await probe(); return }
                catch is CancellationError { throw CancellationError() }
                catch let error as FlayerError where error.detail == "quarkfs.portTaken" || error.category == .permissionDenied {
                    // An explicit refusal is not a transient launch race. Let the user retry after fixing setup.
                    throw error
                }
                catch { last = error }
            case .portTaken:
                throw bridge.portTakenError()
            case .notInstalled:
                throw QuarkFSBridge.notInstalledError()
            case .notRunning, .webDAVStopped, .needsSetup:
                break
            }
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { break }
            try await clock.sleep(for: min(.seconds(interval), remaining))
        }
        switch bridge.status() {
        case .notInstalled: throw QuarkFSBridge.notInstalledError()
        case .portTaken: throw bridge.portTakenError()
        case .webDAVStopped: throw bridge.webDAVStoppedError()
        case .needsSetup: throw bridge.needsSetupError()
        case .available, .availableLegacy:
            if let last { throw last }
            throw FlayerError(category: .timeout, message: FL("连接服务器超时"), recoveries: [.retry])
        case .notRunning:
            if let denied = last as? FlayerError, denied.category == .permissionDenied { throw denied }
            throw bridge.notRunningError()
        }
    }
}
