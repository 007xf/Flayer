import Darwin
import Foundation
@testable import Flayer

/// A make-believe QuarkFS below one private temporary folder: app bundles, a `Runtime` folder and a process table.
/// The process it pretends to be is the test process unless a test names another one, so the peer check of a socket meets a real process ID.
final class SaveEntryWorld: @unchecked Sendable {
    static let token = String(repeating: "aB3_-", count: 8) + "xyz"
    static let start: (seconds: UInt64, microseconds: UInt64) = (1_768_478_400, 120_450)

    let base: URL
    let runtime: URL
    let pid: Int32
    private let lock = NSLock()
    private var installed: URL?
    private var running: [Int32] = []
    private var facts: [Int32: QuarkFSBridge.ProcessFacts] = [:]
    private var pauseCount = 0
    private var whilePausing: (Int) -> Void = { _ in }

    var socketPath: String { runtime.appendingPathComponent("save.sock").path }
    var record: URL { runtime.appendingPathComponent("SaveShare-channel.json") }
    var credential: URL { runtime.appendingPathComponent("SaveShare-credential.json") }
    var pauses: Int { lock.withLock { pauseCount } }

    /// The folder name is short: a socket path holds 103 bytes at most.
    init(pid: Int32 = getpid()) throws {
        self.pid = pid
        base = FileManager.default.temporaryDirectory.appendingPathComponent("qfs-" + UUID().uuidString.prefix(8))
        runtime = base.appendingPathComponent("Runtime")
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    func remove() { try? FileManager.default.removeItem(at: base) }

    @discardableResult
    func makeApp(_ name: String = "QuarkFS", id: String = "com.holmes.QuarkFS", versions: Any? = [1]) throws -> URL {
        let app = base.appendingPathComponent(name + ".app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleIdentifier": id, "CFBundleShortVersionString": "2.1.0"]
        info["QuarkFSSaveShareProtocolVersions"] = versions
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data().write(to: app.appendingPathComponent("Contents/MacOS/QuarkFS"))
        return app
    }
    func install(_ app: URL?) { lock.withLock { installed = app } }
    /// The process table says that `pid` runs the executable of `app`.
    func run(_ app: URL, start: (UInt64, UInt64) = SaveEntryWorld.start, zombie: Bool = false) {
        lock.withLock {
            running = [pid]
            facts[pid] = .init(startSeconds: start.0, startMicroseconds: start.1,
                               path: app.appendingPathComponent("Contents/MacOS/QuarkFS").path, isZombie: zombie)
        }
    }
    func stopRunning() { lock.withLock { running = []; facts = [:] } }
    func whenPausing(_ action: @escaping (Int) -> Void) { lock.withLock { whilePausing = action } }

    /// Writes a private JSON file; an override of `NSNull` removes the field.
    private func write(_ fields: [String: Any], _ overrides: [String: Any], to url: URL, mode: Int) throws {
        let merged = fields.merging(overrides) { $1 }.filter { !($0.value is NSNull) }
        try? FileManager.default.removeItem(at: url)
        try JSONSerialization.data(withJSONObject: merged).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }
    private var identity: [String: Any] {
        ["schemaVersion": 1, "pid": Int(pid), "startSeconds": Self.start.seconds, "startMicroseconds": Self.start.microseconds]
    }
    func writeRecord(_ overrides: [String: Any] = [:], mode: Int = 0o600) throws {
        try write(identity.merging(["appVersion": "2.1.0", "supportedProtocolVersions": [1], "enabled": true, "socketName": "save.sock",
                                    "credentialName": "SaveShare-credential.json"]) { $1 }, overrides, to: record, mode: mode)
    }
    func writeOffRecord(reason: String? = nil) throws {
        try writeRecord(["enabled": false, "socketName": NSNull(), "credentialName": NSNull(), "unavailableReason": reason ?? NSNull()])
    }
    func writeCredential(_ overrides: [String: Any] = [:], mode: Int = 0o600) throws {
        try write(identity.merging(["token": Self.token]) { $1 }, overrides, to: credential, mode: mode)
    }
    /// Leaves a socket file nobody listens on.
    func bindSocketFile(mode: mode_t = 0o600) throws {
        let fd = try SaveEntryServer.bound(to: socketPath, mode: mode)
        close(fd)
    }
    /// An installed, running QuarkFS whose save entry is on.
    func turnOn(socketFile: Bool = true) throws {
        let app = try makeApp()
        install(app)
        run(app)
        try writeCredential()
        try writeRecord()
        if socketFile { try bindSocketFile() }
    }

    var discovery: QuarkFSSaveDiscovery {
        .init(runtimeFolder: runtime,
              installedApplication: { [self] in lock.withLock { installed } },
              runningProcesses: { [self] in lock.withLock { running } },
              processFacts: { [self] pid in lock.withLock { facts[pid] } },
              pause: { [self] in
                  let (count, action) = lock.withLock { pauseCount += 1; return (pauseCount, whilePausing) }
                  action(count)
              })
    }
}

/// The other end of the save entry: takes connections on a Unix socket one after another and lets a script answer them.
final class SaveEntryServer: @unchecked Sendable {
    struct Peer {
        let fd: Int32
        /// The next request frame; nil when the client left first.
        func request() -> [String: Any]? { requestBytes().flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
        func requestBytes() -> Data? {
            guard let head = read(4) else { return nil }
            return read(head.reduce(0) { $0 << 8 | Int($1) })
        }
        func read(_ size: Int) -> Data? {
            var data = Data(count: size), offset = 0
            while offset < size {
                let count = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + offset, size - offset) }
                guard count > 0 else { return nil }
                offset += count
            }
            return data
        }
        func send(_ bytes: Data) { _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, bytes.count) } }
        func answer(_ payload: Data) { send(withUnsafeBytes(of: UInt32(payload.count).bigEndian) { Data($0) } + payload) }
        func answer(_ object: [String: Any]) { answer(try! JSONSerialization.data(withJSONObject: object)) }
        func succeed(_ request: [String: Any]?, _ result: [String: Any]) {
            answer(["protocolVersion": 1, "requestId": request?["requestId"] ?? "", "ok": true, "result": result])
        }
        func refuse(_ request: [String: Any]?, _ kind: String, _ fields: [String: Any] = [:]) {
            answer(["protocolVersion": 1, "requestId": request?["requestId"] ?? "", "ok": false,
                    "error": fields.merging(["kind": kind]) { $1 }])
        }
    }

    private let bell: Int32
    private let lock = NSLock()
    private var accepted = 0
    var connections: Int { lock.withLock { accepted } }

    /// `script` runs for each connection with its number, counted from 1; the connection is closed when it returns.
    init(_ world: SaveEntryWorld, script: @escaping @Sendable (Peer, Int) -> Void) throws {
        try? FileManager.default.removeItem(atPath: world.socketPath)
        let fd = try Self.bound(to: world.socketPath, mode: 0o600)
        // Set here, for every connection inherits it: it cannot be set on one whose client has left.
        var ends: [Int32] = [0, 0], on: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0, listen(fd, 8) == 0,
              pipe(&ends) == 0 else { throw POSIXError(.EIO) }
        let stopped = ends[0]
        bell = ends[1]
        // Only the thread closes what it waits on: a number closed by `stop` could already be the socket of the next test.
        Thread { [self] in
            defer { close(fd); close(stopped) }
            while true {
                var waits = [pollfd(fd: stopped, events: Int16(POLLIN), revents: 0), pollfd(fd: fd, events: Int16(POLLIN), revents: 0)]
                guard poll(&waits, 2, -1) > 0, waits[0].revents == 0 else { return }
                let peer = accept(fd, nil, nil)
                guard peer >= 0 else { return }
                let number = lock.withLock { accepted += 1; return accepted }
                script(Peer(fd: peer), number)
                close(peer)
            }
        }.start()
    }
    func stop() { close(bell) }

    static func bound(to path: String, mode: mode_t) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { target in bytes.withUnsafeBytes { target.copyMemory(from: $0) } }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        let done = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        } }
        guard fd >= 0, done == 0, chmod(path, mode) == 0 else { throw POSIXError(.EIO) }
        return fd
    }
}
