import Darwin
import Foundation

/// Finds the save entry of the QuarkFS that runs now, in the order QuarkFS lays down in its `docs/save-share-channel.md`, section 1.3.
/// Only reads: a file with a wrong owner or mode is refused, never repaired.
struct QuarkFSSaveDiscovery: Sendable {
    /// The one version of the channel this Flayer speaks.
    static let protocolVersion = 1
    /// Twelve pauses of a quarter of a second: QuarkFS gets three seconds to finish starting.
    private static let pauses = 12
    static let pauseLength = Duration.milliseconds(250)

    /// Where to connect, and the process that must answer there. The token is kept out of every description.
    struct Endpoint: Sendable, CustomStringConvertible, CustomReflectable {
        let socketPath: String
        let token: String
        fileprivate let process: ProcessID
        var description: String { "QuarkFS save entry" }
        var customMirror: Mirror { Mirror(self, children: [:]) }
    }
    /// A process ID alone may have been given to another process since.
    fileprivate struct ProcessID: Sendable, Equatable, Decodable {
        let pid: Int32
        let startSeconds: UInt64
        let startMicroseconds: UInt64
    }
    private struct Record: Decodable {
        let schemaVersion: Int
        let supportedProtocolVersions: [Int]
        let enabled: Bool
        let unavailableReason: String?
        let socketName: String?
        let credentialName: String?
    }
    private struct Credential: Decodable { let schemaVersion: Int; let token: String }
    /// `waiting` may still change by itself; after the last pause its obstacle is the answer.
    private enum Look { case ready(Endpoint), blocked(QuarkFSSaveObstacle), waiting(QuarkFSSaveObstacle) }

    let runtimeFolder: URL
    let installedApplication: @Sendable () -> URL?
    let runningProcesses: @Sendable () -> [Int32]
    let processFacts: @Sendable (Int32) -> QuarkFSBridge.ProcessFacts?
    let pause: @Sendable () async throws -> Void

    func find() async throws -> Endpoint {
        var left = Self.pauses
        while true {
            switch look() {
            case .ready(let endpoint): return endpoint
            case .blocked(let obstacle): throw QuarkFSSaveError.unavailable(obstacle)
            case .waiting(let obstacle):
                guard left > 0 else { throw QuarkFSSaveError.unavailable(obstacle) }
                left -= 1
                try await pause()
            }
        }
    }

    /// Whether the process at the other end of a connection is still the QuarkFS the endpoint was read from.
    func accepts(peer: Int32, for endpoint: Endpoint) -> Bool {
        peer == endpoint.process.pid && isQuarkFS(endpoint.process)
    }

    /// A copy that runs counts as well: Launch Services may not know it.
    var isInstalled: Bool { installedApplication() != nil || !runningProcesses().isEmpty }

    private func look() -> Look {
        guard let (record, process) = liveRecord() else { return lookWithoutRecord() }
        guard record.supportedProtocolVersions.contains(Self.protocolVersion) else { return .blocked(.versionNotSupported) }
        guard record.enabled else {
            switch record.unavailableReason {
            case nil: return .blocked(.disabled)
            case "starting": return .waiting(.enabledUnavailable)
            default: return .blocked(.enabledUnavailable)
            }
        }
        guard record.socketName == "save.sock", record.credentialName == "SaveShare-credential.json" else { return .blocked(.enabledUnavailable) }
        let socketPath = runtimeFolder.appendingPathComponent("save.sock").path
        // QuarkFS replaces these files one after another when the entry is turned off and on, so a mismatch may pass.
        guard let data = Self.privateFile(runtimeFolder.appendingPathComponent("SaveShare-credential.json")),
              (try? JSONDecoder().decode(ProcessID.self, from: data)) == process,
              let credential = try? JSONDecoder().decode(Credential.self, from: data), credential.schemaVersion == 1,
              credential.token.utf8.count == 43, credential.token.utf8.allSatisfy(Self.isTokenByte),
              Self.isPrivateSocket(socketPath) else { return .waiting(.enabledUnavailable) }
        return .ready(Endpoint(socketPath: socketPath, token: credential.token, process: process))
    }

    /// Without a live record the bundle tells the cases apart: the copy that runs, else the one Launch Services knows.
    private func lookWithoutRecord() -> Look {
        let running = runningProcesses()
        guard let app = running.lazy.compactMap({ application(of: $0) }).first ?? installedApplication() else {
            return .blocked(running.isEmpty ? .notInstalled : .tooOld)
        }
        guard let versions = Self.information(of: app)?["QuarkFSSaveShareProtocolVersions"] as? [Int] else { return .blocked(.tooOld) }
        guard versions.contains(Self.protocolVersion) else { return .blocked(.versionNotSupported) }
        return running.isEmpty ? .blocked(.notRunning) : .waiting(.restartRequired)
    }

    private func liveRecord() -> (Record, ProcessID)? {
        guard let data = Self.privateFile(runtimeFolder.appendingPathComponent("SaveShare-channel.json")),
              let record = try? JSONDecoder().decode(Record.self, from: data), record.schemaVersion == 1,
              let process = try? JSONDecoder().decode(ProcessID.self, from: data), isQuarkFS(process) else { return nil }
        return (record, process)
    }

    private func isQuarkFS(_ process: ProcessID) -> Bool {
        guard process.pid > 1, let facts = processFacts(process.pid), !facts.isZombie, facts.startSeconds == process.startSeconds,
              facts.startMicroseconds == process.startMicroseconds else { return false }
        return application(of: process.pid) != nil
    }

    /// The QuarkFS bundle a process runs from; nil for any other app.
    private func application(of pid: Int32) -> URL? {
        guard let path = processFacts(pid)?.path else { return nil }
        var url = URL(fileURLWithPath: path)
        while url.pathExtension != "app" {
            guard url.path != "/" else { return nil }
            url.deleteLastPathComponent()
        }
        return Self.information(of: url)?["CFBundleIdentifier"] as? String == QuarkFSBridge.bundleID ? url : nil
    }

    /// Read from the file each time: `Bundle` would keep what it saw before an update.
    private static func information(of app: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    private static func privateFile(_ url: URL) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, isPrivate(info, S_IFREG), info.st_nlink <= 1, (1...16_384).contains(info.st_size) else { return nil }
        return QuarkFSBridge.readExactly(Int(info.st_size)) { read(fd, $0.baseAddress, $0.count) }
    }
    private static func isPrivateSocket(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && isPrivate(info, S_IFSOCK)
    }
    private static func isPrivate(_ info: stat, _ type: mode_t) -> Bool {
        info.st_mode & S_IFMT == type && info.st_uid == geteuid() && info.st_mode & 0o077 == 0
    }
    private static func isTokenByte(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
    }
}

extension QuarkFSSaveDiscovery {
    /// The QuarkFS of this user on this Mac. Looks for nothing until it is asked.
    static let system = QuarkFSSaveDiscovery(
        runtimeFolder: QuarkFSBridge.defaultCredentialsURL.deletingLastPathComponent().appendingPathComponent("Runtime", isDirectory: true),
        installedApplication: { FlayerPlatformActions.applicationURL(bundleID: QuarkFSBridge.bundleID) },
        runningProcesses: { FlayerPlatformActions.runningProcessIDs(bundleID: QuarkFSBridge.bundleID) },
        processFacts: { QuarkFSBridge.systemProcessFacts($0) },
        pause: { try await Task.sleep(for: pauseLength) })
}
