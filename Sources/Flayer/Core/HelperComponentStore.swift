import CryptoKit
import Darwin
import Foundation

/// A parsing helper the update channel knows. `name` is the BackendToolLocator name.
public struct HelperComponentDescriptor: Sendable, Equatable {
    public enum Payload: Sendable, Equatable {
        /// A zip archive; the first listed relative path that exists is the executable.
        case zip(executables: [String])
        /// A single executable stored under this file name.
        case raw(executable: String)
    }
    public enum Checksum: Sendable, Equatable {
        /// One release asset with "<sha256>  <asset>" lines for every asset.
        case sumsFile(String)
        /// "<asset><suffix>" published next to each asset.
        case sidecar(suffix: String)
    }
    public struct Asset: Sendable, Equatable {
        public let name: String
        public let payload: Payload
    }

    public let name: String
    /// "owner/repo" on GitHub.
    public let repository: String
    /// In order of preference.
    public let assets: [Asset]
    public let checksum: Checksum
    /// False when upstream publishes no macOS binary; the channel then only reports the latest tag.
    public let installable: Bool
    public let versionArguments: [String]
}

public enum HelperComponentCatalog {
    public static let ytDLP = HelperComponentDescriptor(
        name: "yt-dlp", repository: "yt-dlp/yt-dlp",
        // The onedir build starts without a per-launch extraction and leaves nothing behind after SIGKILL.
        assets: [.init(name: "yt-dlp_macos.zip", payload: .zip(executables: ["yt-dlp_macos", "yt-dlp_macos/yt-dlp_macos"])),
                 .init(name: "yt-dlp_macos", payload: .raw(executable: "yt-dlp_macos"))],
        checksum: .sumsFile("SHA2-256SUMS"), installable: true, versionArguments: ["--version"])

    /// Optional JavaScript runtime for yt-dlp's YouTube challenge solver.
    public static let deno: HelperComponentDescriptor = {
        #if arch(arm64)
        let asset = "deno-aarch64-apple-darwin.zip"
        #else
        let asset = "deno-x86_64-apple-darwin.zip"
        #endif
        return HelperComponentDescriptor(name: "deno", repository: "denoland/deno",
                                         assets: [.init(name: asset, payload: .zip(executables: ["deno"]))],
                                         checksum: .sidecar(suffix: ".sha256sum"), installable: true, versionArguments: ["--version"])
    }()

    /// Upstream Streamlink ships no macOS binary, so it is check-only unless a project-owned
    /// release repository (Info.plist FlayerStreamlinkReleaseRepository) publishes one.
    public static func streamlink(channel: String? = Bundle.main.object(forInfoDictionaryKey: "FlayerStreamlinkReleaseRepository") as? String) -> HelperComponentDescriptor {
        guard let channel, isRepository(channel) else {
            return .init(name: "streamlink", repository: "streamlink/streamlink", assets: [],
                         checksum: .sumsFile("SHA2-256SUMS"), installable: false, versionArguments: ["--version"])
        }
        return .init(name: "streamlink", repository: channel,
                     assets: [.init(name: "FlayerStreamlink-macos.zip", payload: .zip(executables: ["FlayerStreamlink.app/Contents/MacOS/streamlink"]))],
                     checksum: .sumsFile("SHA2-256SUMS"), installable: true, versionArguments: ["--version"])
    }

    public static var all: [HelperComponentDescriptor] { [ytDLP, streamlink(), deno] }
    public static let names: Set<String> = ["yt-dlp", "streamlink", "deno"]

    public static func descriptor(named name: String) -> HelperComponentDescriptor? { all.first { $0.name == name } }

    static func isRepository(_ text: String) -> Bool {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        return parts.count == 2 && parts.allSatisfy {
            !$0.isEmpty && $0.count <= 100 && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains)
        }
    }
}

/// Dotted numeric versions such as yt-dlp "2026.10.26", deno "v2.5.6" or streamlink "8.6.2".
public enum HelperVersion {
    /// Drops a leading "v"; nil unless one to five dot-separated decimal fields.
    public static func normalized(_ text: String) -> String? {
        var value = Substring(text)
        if value.first == "v" || value.first == "V" { value = value.dropFirst() }
        let fields = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...5).contains(fields.count),
              fields.allSatisfy({ (1...10).contains($0.count) && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return nil }
        return String(value)
    }

    /// Numeric comparison; missing trailing fields count as zero.
    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        guard let a = normalized(lhs)?.split(separator: ".").compactMap({ Int($0) }),
              let b = normalized(rhs)?.split(separator: ".").compactMap({ Int($0) }) else { return nil }
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0, y = index < b.count ? b[index] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    public static func isNewer(_ candidate: String, than current: String) -> Bool { compare(candidate, current) == .orderedDescending }

    /// The first version-shaped word of the first output line:
    /// "2026.10.26" / "streamlink 8.6.2" / "deno 2.5.6 (stable, release, aarch64-apple-darwin)".
    public static func parse(output: Data) -> String? {
        let line = String(decoding: output.prefix(4096), as: UTF8.self).split(whereSeparator: \.isNewline).first ?? ""
        return line.split(whereSeparator: \.isWhitespace).lazy.compactMap { normalized(String($0)) }.first
    }
}

/// Layout under the components root:
/// <name>/versions/<version>/…, <name>/staging/, <name>/state.json, <name>/.lock.
public struct HelperComponentPaths: Sendable, Equatable {
    public let root: URL
    public init(root: URL) { self.root = root.standardizedFileURL }

    /// ~/Library/Application Support/Flayer/Components, or inside the isolated GUI-test root.
    public static var standard: HelperComponentPaths {
        if FlayerUITestEnvironment.requested {
            let base = FlayerUITestEnvironment.rootURL ?? FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-ui-test", isDirectory: true)
            return .init(root: base.appendingPathComponent("Components", isDirectory: true))
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return .init(root: support.appendingPathComponent("Flayer/Components", isDirectory: true))
    }

    public func component(_ name: String) -> URL { root.appendingPathComponent(name, isDirectory: true) }
    public func versions(_ name: String) -> URL { component(name).appendingPathComponent("versions", isDirectory: true) }
    public func staging(_ name: String) -> URL { component(name).appendingPathComponent("staging", isDirectory: true) }
    public func state(_ name: String) -> URL { component(name).appendingPathComponent("state.json") }
    func lock(_ name: String) -> URL { component(name).appendingPathComponent(".lock") }
}

public struct HelperComponentState: Codable, Equatable, Sendable {
    public struct Installation: Codable, Equatable, Sendable {
        public var version: String
        /// Relative to versions/<version>.
        public var relativeExecutable: String
        public var sha256: String
        /// Digest over every path, type, mode and file digest of the installed tree.
        public var treeSHA256: String
        public var installedAt: Date
        /// Recorded for display; ad-hoc signed helpers have none.
        public var teamID: String?
        public var asset: String
    }
    /// A bundled helper file as it was on disk when it was compared with the active update.
    /// Path and volume are left out: they change when the same app runs translocated or
    /// from a remounted disk image, which is not a different helper.
    public struct BundledIdentity: Codable, Equatable, Sendable {
        public var inode: UInt64
        public var size: Int64
        public var modified: Int
        public var modifiedNanoseconds: Int
    }
    public var active: Installation?
    public var previous: Installation?
    public var lastCheck: Date?
    public var latestSeen: String?
    public var preferBundled = false
    /// The bundled helper `active` was last found newer than. A different bundled file
    /// (normally a Flayer update) keeps the update unused until the versions are compared again.
    public var comparedBundled: BundledIdentity?
    /// Failed version probes of `probedBundled`, at most one per launch. They are retried at
    /// later launches before the update is kept without a comparison.
    public var bundledProbeFailures: Int?
    /// The bundled helper `bundledProbeFailures` counts for; a different file starts again at zero.
    public var probedBundled: BundledIdentity?

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        active = try c.decodeIfPresent(Installation.self, forKey: .active)
        previous = try c.decodeIfPresent(Installation.self, forKey: .previous)
        lastCheck = try c.decodeIfPresent(Date.self, forKey: .lastCheck)
        latestSeen = try c.decodeIfPresent(String.self, forKey: .latestSeen)
        preferBundled = try c.decodeIfPresent(Bool.self, forKey: .preferBundled) ?? false
        comparedBundled = try c.decodeIfPresent(BundledIdentity.self, forKey: .comparedBundled)
        bundledProbeFailures = try c.decodeIfPresent(Int.self, forKey: .bundledProbeFailures)
        probedBundled = try c.decodeIfPresent(BundledIdentity.self, forKey: .probedBundled)
    }
}

/// Read side of the update channel, used by BackendToolLocator. A verified update in
/// Application Support is used only while its state, location, ownership, mode and
/// SHA-256 all check out and the bundled helper is still the one it was found newer
/// than; anything else falls back to the bundled helper.
public enum HelperComponentStore {
    public static func state(for name: String, paths: HelperComponentPaths) -> HelperComponentState? {
        let url = paths.state(name)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              info.st_size <= 256 * 1024, let data = try? handle.read(upToCount: 256 * 1024) else { return nil }
        return try? decoder.decode(HelperComponentState.self, from: data)
    }

    public static func activeExecutable(for name: String, paths: HelperComponentPaths = .standard,
                                        environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        activeExecutable(for: name, paths: paths, environment: environment, bundled: BackendToolLocator.bundledExecutable(name))
    }

    /// `bundled` is the helper this Flayer ships. When that file differs from the one the
    /// update was compared with, the bundled helper is used until HelperComponentUpdater
    /// compares the versions again (at launch, or in the settings section).
    public static func activeExecutable(for name: String, paths: HelperComponentPaths, environment: [String: String], bundled: URL?) -> URL? {
        guard environment["FLAYER_BUNDLED_DEPENDENCIES_ONLY"] != "1", HelperComponentCatalog.names.contains(name),
              let state = state(for: name, paths: paths), !state.preferBundled, let active = state.active,
              state.comparedBundled == bundledIdentity(of: bundled) else { return nil }
        return verifiedExecutable(active, name: name, paths: paths)
    }

    /// The bundled file's stat identity; nil when there is none.
    public static func bundledIdentity(of url: URL?) -> HelperComponentState.BundledIdentity? {
        guard let url else { return nil }
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return .init(inode: UInt64(info.st_ino), size: Int64(info.st_size),
                     modified: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec)
    }

    /// The installation's executable when it is inside the root, owned by this user, not
    /// group/world writable, executable, and still hashes to the recorded SHA-256.
    static func verifiedExecutable(_ installation: HelperComponentState.Installation, name: String, paths: HelperComponentPaths) -> URL? {
        guard HelperVersion.normalized(installation.version) == installation.version,
              isSafeRelativePath(installation.relativeExecutable) else { return nil }
        let url = paths.versions(name).appendingPathComponent(installation.version, isDirectory: true)
            .appendingPathComponent(installation.relativeExecutable)
        let root = paths.root.resolvingSymlinksInPath().path + "/"
        guard url.resolvingSymlinksInPath().path.hasPrefix(root) else { return nil }
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o022 == 0, access(url.path, X_OK) == 0 else { return nil }
        let identity = FileIdentity(info)
        if verified.matches(url.path, identity: identity, sha256: installation.sha256) { return url }
        guard let digest = sha256(of: url), digest == installation.sha256 else { return nil }
        verified.store(url.path, identity: identity, sha256: digest)
        return url
    }

    /// True when the yt-dlp at `url` is known to accept `--js-runtimes` (2025.11 or later):
    /// a verified update records its version, and the bundled helper is pinned newer.
    public static func ytDLPSupportsJSRuntimes(_ url: URL, paths: HelperComponentPaths = .standard) -> Bool {
        if let active = state(for: "yt-dlp", paths: paths)?.active,
           let updated = verifiedExecutable(active, name: "yt-dlp", paths: paths),
           updated.standardizedFileURL.path == url.standardizedFileURL.path {
            return !HelperVersion.isNewer("2025.11", than: active.version)
        }
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath().path + "/"
        return url.resolvingSymlinksInPath().path.hasPrefix(bundle)
    }

    static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, path.count < 1024, !path.hasPrefix("/"), !path.contains("\0"), !path.contains("\\") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static func sha256(of url: URL) -> String? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do { chunk = try handle.read(upToCount: 1 << 20) } catch { return nil }
            // nil or empty marks the end of the file.
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder
    }()

    struct FileIdentity: Equatable {
        let device: Int64, inode: UInt64, size: Int64
        let modified: Int, modifiedNanoseconds: Int, changed: Int, changedNanoseconds: Int
        init(_ info: stat) {
            device = Int64(info.st_dev); inode = UInt64(info.st_ino); size = Int64(info.st_size)
            modified = info.st_mtimespec.tv_sec; modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec; changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    /// The hash is recomputed only when the file's identity changes.
    private final class VerificationCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (FileIdentity, String)] = [:]
        func matches(_ path: String, identity: FileIdentity, sha256: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard let entry = entries[path] else { return false }
            return entry.0 == identity && entry.1 == sha256
        }
        func store(_ path: String, identity: FileIdentity, sha256: String) {
            lock.lock(); entries[path] = (identity, sha256); lock.unlock()
        }
    }
    private static let verified = VerificationCache()
}
