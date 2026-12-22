import CryptoKit
import Darwin
import Foundation
import Security

/// The parts of a GitHub "latest release" response the channel uses.
public struct HelperRelease: Sendable, Equatable {
    public struct Asset: Sendable, Equatable {
        public let name: String
        public let url: URL
        public let size: Int
        /// Lowercase hex of the API's "sha256:…" digest, when GitHub provides one.
        public let sha256: String?
    }
    public let tag: String
    /// The tag without a leading "v".
    public let version: String
    public let assets: [Asset]

    public func asset(named name: String) -> Asset? { assets.first { $0.name == name } }

    /// Drafts, prereleases and non-numeric tags are rejected; malformed assets are skipped.
    public static func parse(_ data: Data) throws -> HelperRelease {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = root["tag_name"] as? String, tag.count <= 64, let version = HelperVersion.normalized(tag),
              root["draft"] as? Bool != true, root["prerelease"] as? Bool != true,
              let list = root["assets"] as? [[String: Any]] else { throw HelperUpdateError.invalidRelease }
        var assets: [Asset] = []
        for item in list.prefix(1000) {
            guard let name = item["name"] as? String, isAssetName(name),
                  let text = item["browser_download_url"] as? String, let url = URL(string: text),
                  let size = item["size"] as? Int, size >= 0,
                  (item["state"] as? String ?? "uploaded") == "uploaded" else { continue }
            var digest: String?
            if let raw = item["digest"] as? String, raw.hasPrefix("sha256:") {
                guard let hex = HelperChecksum.hex(String(raw.dropFirst(7))) else { continue }
                digest = hex
            }
            assets.append(.init(name: name, url: url, size: size, sha256: digest))
        }
        return .init(tag: tag, version: version, assets: assets)
    }

    static func isAssetName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 255 && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }
}

/// "<sha256> <space|*><name>" lines as written by shasum/sha256sum.
public enum HelperChecksum {
    /// The single entry for `name`. Missing or duplicate entries are rejected. A sidecar
    /// file may hold the bare digest instead.
    public static func digest(in text: String, for name: String, allowBare: Bool = false) throws -> String {
        var found: [String] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.count >= 64, let digest = hex(String(line.prefix(64))) else { continue }
            let rest = line.dropFirst(64)
            if rest.isEmpty {
                if allowBare { found.append(digest) }
                continue
            }
            guard rest.hasPrefix(" "), let marker = rest.dropFirst().first, marker == " " || marker == "*",
                  rest.dropFirst(2) == name else { continue }
            found.append(digest)
        }
        guard found.count == 1 else { throw HelperUpdateError.checksumUnavailable }
        return found[0]
    }

    static func hex(_ text: String) -> String? {
        guard text.count == 64, text.allSatisfy({ $0.isHexDigit && $0.isASCII }) else { return nil }
        return text.lowercased()
    }
}

public enum HelperUpdateError: Error, Equatable, LocalizedError {
    case rateLimited, releaseUnavailable(Int), invalidRelease, noCompatibleAsset, checkOnly, upToDate
    case checksumUnavailable, checksumMismatch, downloadRejected, transfer(BoundedHTTPTransfer.TransferError)
    case unsafeArchive, executableMissing, signatureInvalid, smokeTestFailed, versionMismatch
    case busy, nothingToRollBack, storage

    public var errorDescription: String? {
        switch self {
        case .rateLimited: return FL("GitHub 请求次数已达上限，请稍后再试")
        case .releaseUnavailable(let status): return status == 404 ? FL("没有找到发布页") : FL("GitHub 返回了错误状态（\(status)）")
        case .invalidRelease: return FL("发布页信息无法识别")
        case .noCompatibleAsset: return FL("最新版本没有适用于 macOS 的文件")
        case .checkOnly: return FL("上游没有提供 macOS 程序，此组件随 Flayer 更新")
        case .upToDate: return FL("已是最新版本")
        case .checksumUnavailable: return FL("发布页缺少此文件的 SHA-256 校验值")
        case .checksumMismatch: return FL("下载文件的 SHA-256 与发布页不一致，已保留原版本")
        case .downloadRejected: return FL("下载地址或文件大小与发布页不符")
        case .transfer(let error): return error.errorDescription
        case .unsafeArchive: return FL("压缩包包含不安全的路径、链接或权限，已保留原版本")
        case .executableMissing: return FL("压缩包中没有找到可执行文件")
        case .signatureInvalid: return FL("可执行文件的代码签名无效，已保留原版本")
        case .smokeTestFailed: return FL("新版本无法正常运行，已保留原版本")
        case .versionMismatch: return FL("新版本报告的版本号与发布页不一致，已保留原版本")
        case .busy: return FL("另一个组件更新正在进行")
        case .nothingToRollBack: return FL("没有可回退的上一版本")
        case .storage: return FL("无法写入组件目录")
        }
    }
}

/// GitHub without a token. Downloads are HTTPS only, and redirects may only reach
/// GitHub's release hosts.
public struct HelperUpdateEndpoints: Sendable {
    public let apiBase: URL
    public let downloadHosts: Set<String>
    let makeConfiguration: @Sendable () -> URLSessionConfiguration

    public static let github = HelperUpdateEndpoints(
        apiBase: URL(string: "https://api.github.com/")!,
        downloadHosts: ["github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com"],
        makeConfiguration: { .ephemeral })

    /// Tests pass a configuration whose URLProtocol fixture answers every request locally.
    init(apiBase: URL, downloadHosts: Set<String>, makeConfiguration: @escaping @Sendable () -> URLSessionConfiguration) {
        self.apiBase = apiBase; self.downloadHosts = downloadHosts; self.makeConfiguration = makeConfiguration
    }

    func latestRelease(_ repository: String) -> URL { apiBase.appendingPathComponent("repos/" + repository + "/releases/latest") }
    func configuration(timeout: TimeInterval) -> URLSessionConfiguration {
        BoundedHTTPTransfer.hardenedConfiguration(makeConfiguration(), timeout: timeout)
    }
}

public struct HelperSignatureInfo: Sendable, Equatable {
    public let teamID: String?
    public init(teamID: String?) { self.teamID = teamID }
}

public protocol HelperSignatureValidating: Sendable {
    func validate(_ executable: URL) throws -> HelperSignatureInfo
}

/// Checks the embedded signature of every architecture slice. Ad-hoc signatures are
/// accepted because upstream yt-dlp has no Team ID; a Team ID is recorded when present.
/// Helpers are never re-signed.
public struct HelperCodeSignatureValidator: HelperSignatureValidating {
    public init() {}
    public func validate(_ executable: URL) throws -> HelperSignatureInfo {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(executable as CFURL, [], &staticCode) == errSecSuccess, let code = staticCode,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), nil) == errSecSuccess else {
            throw HelperUpdateError.signatureInvalid
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess else {
            throw HelperUpdateError.signatureInvalid
        }
        let team = (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
        return .init(teamID: team)
    }
}

/// Zip checks before and after `/usr/bin/ditto` extracts into the private staging tree.
enum HelperArchive {
    static let maximumEntries = 50_000
    static let maximumExpandedBytes: UInt64 = 1 << 30

    /// Reads the central directory: no absolute, "..", backslash or NUL names, no entry
    /// below an archived symlink, no encrypted or ZIP64 entries, no setuid/setgid or
    /// special file modes, bounded size.
    static func prescan(_ zip: URL) throws {
        guard let handle = try? FileHandle(forReadingFrom: zip) else { throw HelperUpdateError.unsafeArchive }
        defer { try? handle.close() }
        do {
            let size = try handle.seekToEnd()
            guard size >= 22 else { throw HelperUpdateError.unsafeArchive }
            let tailLength = min(size, 22 + 65_535)
            try handle.seek(toOffset: size - tailLength)
            let tail = [UInt8](try handle.read(upToCount: Int(tailLength)) ?? Data())
            var end: Int?
            var index = tail.count - 22
            while index >= 0 {
                if tail[index] == 0x50, tail[index + 1] == 0x4b, tail[index + 2] == 0x05, tail[index + 3] == 0x06 { end = index; break }
                index -= 1
            }
            guard let end else { throw HelperUpdateError.unsafeArchive }
            let total = Int(u16(tail, end + 10)), directorySize = u32(tail, end + 12), directoryOffset = u32(tail, end + 16)
            guard total != 0xFFFF, directorySize != 0xFFFF_FFFF, directoryOffset != 0xFFFF_FFFF, total <= maximumEntries,
                  UInt64(directoryOffset) + UInt64(directorySize) <= size else { throw HelperUpdateError.unsafeArchive }
            try handle.seek(toOffset: UInt64(directoryOffset))
            let directory = [UInt8](try handle.read(upToCount: Int(directorySize)) ?? Data())
            guard directory.count == Int(directorySize) else { throw HelperUpdateError.unsafeArchive }
            var offset = 0
            var expanded: UInt64 = 0
            var names: [String] = [], symlinks: Set<String> = []
            for _ in 0..<total {
                guard offset + 46 <= directory.count, u32(directory, offset) == 0x0201_4b50 else { throw HelperUpdateError.unsafeArchive }
                let madeBy = u16(directory, offset + 4), flags = u16(directory, offset + 8)
                let compressed = u32(directory, offset + 20), uncompressed = u32(directory, offset + 24)
                let nameLength = Int(u16(directory, offset + 28)), extraLength = Int(u16(directory, offset + 30))
                let commentLength = Int(u16(directory, offset + 32)), external = u32(directory, offset + 38)
                guard offset + 46 + nameLength <= directory.count, flags & 1 == 0,
                      compressed != 0xFFFF_FFFF, uncompressed != 0xFFFF_FFFF else { throw HelperUpdateError.unsafeArchive }
                let bytes = Array(directory[(offset + 46)..<(offset + 46 + nameLength)])
                guard isSafeEntryName(bytes) else { throw HelperUpdateError.unsafeArchive }
                let name = String(decoding: bytes, as: UTF8.self)
                let trimmed = name.hasSuffix("/") ? String(name.dropLast()) : name
                names.append(trimmed)
                if [3, 19].contains(madeBy >> 8) {
                    let mode = external >> 16
                    guard [0, 0o100000, 0o040000, 0o120000].contains(mode & 0o170000), mode & 0o6000 == 0 else { throw HelperUpdateError.unsafeArchive }
                    if mode & 0o170000 == 0o120000 { symlinks.insert(folded(trimmed)) }
                }
                expanded += UInt64(uncompressed)
                guard expanded <= maximumExpandedBytes else { throw HelperUpdateError.unsafeArchive }
                offset += 46 + nameLength + extraLength + commentLength
            }
            // Extraction would otherwise write through a link the archive itself created. Names are
            // compared as the default case- and normalization-insensitive APFS volume resolves them.
            for name in names {
                let components = folded(name).split(separator: "/")
                for length in components.indices.dropLast() where symlinks.contains(components[...length].joined(separator: "/")) {
                    throw HelperUpdateError.unsafeArchive
                }
            }
        } catch let error as HelperUpdateError { throw error
        } catch { throw HelperUpdateError.unsafeArchive }
    }

    /// Case-folded, canonically decomposed form of an entry path.
    static func folded(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: nil).decomposedStringWithCanonicalMapping
    }

    static func isSafeEntryName(_ bytes: [UInt8]) -> Bool {
        guard !bytes.isEmpty, bytes.first != UInt8(ascii: "/"), !bytes.contains(0), !bytes.contains(UInt8(ascii: "\\")) else { return false }
        var components = String(decoding: bytes, as: UTF8.self).split(separator: "/", omittingEmptySubsequences: false)
        if components.count > 1, components.last == "" { components.removeLast() }
        return components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// Walks the extracted tree without following links. Symlinks must be relative and
    /// resolve inside the tree, setuid/setgid and special files are rejected, group/other
    /// write is removed and any quarantine attribute is cleared. Returns the tree digest.
    static func validateTree(_ tree: URL) throws -> String {
        guard let root = realPath(tree.path) else { throw HelperUpdateError.unsafeArchive }
        var lines: [String] = []
        var count = 0
        func walk(_ relative: String) throws {
            let directory = relative.isEmpty ? tree.path : tree.path + "/" + relative
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { throw HelperUpdateError.unsafeArchive }
            for name in names.sorted() {
                count += 1
                guard count <= maximumEntries else { throw HelperUpdateError.unsafeArchive }
                let entry = relative.isEmpty ? name : relative + "/" + name
                let path = tree.path + "/" + entry
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & (S_ISUID | S_ISGID) == 0 else { throw HelperUpdateError.unsafeArchive }
                if getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0 {
                    removexattr(path, "com.apple.quarantine", XATTR_NOFOLLOW)
                }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    let mode = (info.st_mode | 0o700) & 0o755
                    if mode != info.st_mode & 0o7777 { chmod(path, mode) }
                    lines.append("d " + entry)
                    try walk(entry)
                case S_IFREG:
                    let mode = info.st_mode & 0o7777 & ~0o022
                    if mode != info.st_mode & 0o7777 { chmod(path, mode) }
                    guard let digest = HelperComponentStore.sha256(of: URL(fileURLWithPath: path)) else { throw HelperUpdateError.unsafeArchive }
                    lines.append("f " + entry + " " + String(mode, radix: 8) + " " + digest)
                case S_IFLNK:
                    guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path), !target.hasPrefix("/"),
                          let resolved = realPath(path), resolved == root || resolved.hasPrefix(root + "/") else { throw HelperUpdateError.unsafeArchive }
                    lines.append("l " + entry + " " + target)
                default:
                    throw HelperUpdateError.unsafeArchive
                }
            }
        }
        try walk("")
        return SHA256.hash(data: Data(lines.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Best-effort removal that also handles directories extracted without owner write.
    static func remove(_ url: URL) {
        if (try? FileManager.default.removeItem(at: url)) != nil { return }
        chmod(url.path, 0o700)
        if let enumerator = FileManager.default.enumerator(atPath: url.path) {
            for case let entry as String in enumerator {
                var info = stat()
                let path = url.path + "/" + entry
                if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { chmod(path, (info.st_mode | 0o700) & 0o7777) }
            }
        }
        try? FileManager.default.removeItem(at: url)
    }

    static func realPath(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 { UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8 }
    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }
}

public enum HelperInstallPhase: Sendable {
    case checking, downloading, verifying, installing
    public var label: String {
        switch self {
        case .checking: return FL("正在读取发布页…")
        case .downloading: return FL("正在下载…")
        case .verifying: return FL("正在校验…")
        case .installing: return FL("正在安装…")
        }
    }
}

public struct HelperComponentStatus: Sendable {
    public let name: String
    public let state: HelperComponentState
    /// The verified update the locator would use, if any.
    public let activeExecutable: URL?
    public let bundledExecutable: URL?
    public let bundledVersion: String?
}

/// Update channel for the live/web parsing helpers. Downloads happen only when asked,
/// are checked against the release's SHA-256 (checksum file and API digest must agree),
/// unpacked into a private staging tree, signature-checked and smoke-tested, then
/// published with RENAME_EXCL. state.json switches atomically; any failure before that
/// leaves the previous state, and the bundled helper always remains as the fallback.
public actor HelperComponentUpdater {
    public static let shared = HelperComponentUpdater()
    public static let maximumDownloadBytes = 256 * 1024 * 1024
    public static let userAgent = "Flayer/\(AppInfo.version)"

    public nonisolated let paths: HelperComponentPaths
    private let endpoints: HelperUpdateEndpoints
    private let signatureValidator: any HelperSignatureValidating
    private let bundledExecutable: @Sendable (String) -> URL?
    /// The bundled helper whose failed probe this process already counted, per component.
    private var countedProbeFailures: [String: HelperComponentState.BundledIdentity] = [:]

    public init(paths: HelperComponentPaths = .standard, endpoints: HelperUpdateEndpoints = .github,
                signatureValidator: any HelperSignatureValidating = HelperCodeSignatureValidator(),
                bundledExecutable: @escaping @Sendable (String) -> URL? = { BackendToolLocator.bundledExecutable($0) }) {
        self.paths = paths; self.endpoints = endpoints
        self.signatureValidator = signatureValidator; self.bundledExecutable = bundledExecutable
    }

    // MARK: Checking

    public func checkLatest(_ descriptor: HelperComponentDescriptor) async throws -> HelperRelease {
        guard HelperComponentCatalog.isRepository(descriptor.repository) else { throw HelperUpdateError.invalidRelease }
        var request = URLRequest(url: endpoints.latestRelease(descriptor.repository))
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let response = try await transfer(request, maximumBytes: 2 * 1024 * 1024, redirects: .sameOrigin(maximum: 3), timeout: 30)
        let status = response.http.statusCode
        if (200...299).contains(status) { return try HelperRelease.parse(response.data) }
        if status == 429 || (status == 403 && response.http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0") {
            throw HelperUpdateError.rateLimited
        }
        throw HelperUpdateError.releaseUnavailable(status)
    }

    /// Fetches the latest release and records it as seen.
    @discardableResult
    public func check(_ descriptor: HelperComponentDescriptor) async throws -> HelperRelease {
        do {
            let release = try await checkLatest(descriptor)
            record(descriptor.name) { $0.lastCheck = Date(); $0.latestSeen = release.version }
            return release
        } catch {
            if !(error is CancellationError) { record(descriptor.name) { $0.lastCheck = Date() } }
            throw error
        }
    }

    /// Checks every catalog component; failures only update the check time.
    @discardableResult
    public func checkAll() async -> [String: HelperRelease] {
        var releases: [String: HelperRelease] = [:]
        for descriptor in HelperComponentCatalog.all {
            if let release = try? await check(descriptor) { releases[descriptor.name] = release }
        }
        return releases
    }

    public static func isWeeklyCheckDue(paths: HelperComponentPaths = .standard, now: Date = Date()) -> Bool {
        HelperComponentCatalog.all.contains { descriptor in
            guard let last = HelperComponentStore.state(for: descriptor.name, paths: paths)?.lastCheck else { return true }
            return now.timeIntervalSince(last) >= 7 * 24 * 3600
        }
    }

    /// Launch-time weekly check at utility priority. It never installs and never shows
    /// UI; the result appears in the settings section.
    public static func scheduleWeeklyCheck(enabled: Bool) {
        guard enabled, !FlayerUITestEnvironment.requested else { return }
        Task.detached(priority: .utility) {
            guard isWeeklyCheckDue() else { return }
            await HelperComponentUpdater.shared.checkAll()
        }
    }

    /// True when `version` is newer than everything currently in use: the active update
    /// (unless the bundled copy is preferred) and the bundled helper.
    public static func offersUpdate(_ version: String, state: HelperComponentState, bundledVersion: String?) -> Bool {
        guard HelperVersion.normalized(version) != nil else { return false }
        let current = [state.preferBundled ? nil : state.active?.version, bundledVersion].compactMap { $0 }
        return current.allSatisfy { HelperVersion.isNewer(version, than: $0) }
    }

    public func status(_ descriptor: HelperComponentDescriptor) async -> HelperComponentStatus {
        let name = descriptor.name
        let bundled = bundledExecutable(name)
        let identity = HelperComponentStore.bundledIdentity(of: bundled)
        let bundledVersion = await version(of: bundled, descriptor)
        var state = HelperComponentStore.state(for: name, paths: paths) ?? HelperComponentState()
        if let active = state.active, !state.preferBundled {
            // After a Flayer update the bundled helper can be as new as the downloaded one.
            // A probe that fails (a timeout on a first launch) is tried again later; only a
            // bundled helper that keeps reporting no version leaves the update in use, as before.
            let bundledIsCurrent = bundledVersion.map { !HelperVersion.isNewer(active.version, than: $0) } ?? false
            let probeFailed = identity != nil && bundledVersion == nil
            // One failure per bundled file and launch: the settings section asking again (or two
            // overlapping calls) must not use up the attempts meant for later launches.
            let counted = probeFailed && countedProbeFailures[name] == identity
            if !counted, bundledIsCurrent || state.comparedBundled != identity {
                if probeFailed { countedProbeFailures[name] = identity }
                let compare: (inout HelperComponentState) -> Void = {
                    let failures = ($0.probedBundled == identity ? $0.bundledProbeFailures ?? 0 : 0) + 1
                    if probeFailed && failures < Self.bundledProbeAttempts {
                        $0.bundledProbeFailures = failures
                        $0.probedBundled = identity
                        return
                    }
                    if bundledIsCurrent { $0.preferBundled = true }
                    $0.comparedBundled = identity
                    $0.bundledProbeFailures = nil
                    $0.probedBundled = nil
                }
                compare(&state)
                record(name) {
                    guard $0.active == active else { return }
                    compare(&$0)
                }
            }
        }
        return HelperComponentStatus(name: name, state: state,
                                     activeExecutable: HelperComponentStore.activeExecutable(
                                        for: name, paths: paths, environment: ProcessInfo.processInfo.environment, bundled: bundled),
                                     bundledExecutable: bundled, bundledVersion: bundledVersion)
    }

    /// Compares again every downloaded helper whose bundled counterpart changed since the
    /// last comparison, normally after a Flayer update. Local only; an unchanged bundle costs a stat.
    public func reconcileBundled() async {
        for descriptor in HelperComponentCatalog.all {
            guard let state = HelperComponentStore.state(for: descriptor.name, paths: paths), state.active != nil, !state.preferBundled,
                  state.comparedBundled != HelperComponentStore.bundledIdentity(of: bundledExecutable(descriptor.name)) else { continue }
            _ = await status(descriptor)
        }
    }

    /// Launches whose version probe of a changed bundled helper may fail before the update is kept anyway.
    static let bundledProbeAttempts = 3

    /// Launch-time reconciliation at utility priority, independent of the weekly check.
    public static func scheduleBundledReconciliation() {
        Task.detached(priority: .utility) { await HelperComponentUpdater.shared.reconcileBundled() }
    }

    // MARK: Installing

    @discardableResult
    public func install(_ descriptor: HelperComponentDescriptor, release known: HelperRelease? = nil,
                        progress: @escaping @Sendable (HelperInstallPhase) -> Void = { _ in }) async throws -> HelperComponentState.Installation {
        guard descriptor.installable, !descriptor.assets.isEmpty else { throw HelperUpdateError.checkOnly }
        let name = descriptor.name
        try prepareDirectories(name)
        let lock = try ComponentLock(paths.lock(name))
        defer { lock.release() }
        clearStaging(name)

        progress(.checking)
        let release: HelperRelease
        if let known { release = known } else { release = try await checkLatest(descriptor) }
        let state = HelperComponentStore.state(for: name, paths: paths) ?? HelperComponentState()
        let bundled = bundledExecutable(name)
        let bundledIdentity = HelperComponentStore.bundledIdentity(of: bundled)
        let bundledVersion = await version(of: bundled, descriptor)
        guard Self.offersUpdate(release.version, state: state, bundledVersion: bundledVersion) else { throw HelperUpdateError.upToDate }

        // The same version is still on disk (bundled preferred, or rolled back): re-verify and switch.
        if let kept = [state.active, state.previous].compactMap({ $0 }).first(where: { $0.version == release.version }),
           HelperComponentStore.verifiedExecutable(kept, name: name, paths: paths) != nil {
            var next = state
            if state.active?.version != kept.version { next.previous = state.active; next.active = kept }
            next.preferBundled = false
            next.comparedBundled = bundledIdentity
            next.bundledProbeFailures = nil
            next.probedBundled = nil
            next.latestSeen = release.version
            try Self.write(next, name: name, paths: paths)
            return kept
        }

        guard let (wanted, asset) = descriptor.assets.lazy.compactMap({ wanted in release.asset(named: wanted.name).map { (wanted, $0) } }).first else {
            throw HelperUpdateError.noCompatibleAsset
        }
        let staging = paths.staging(name).appendingPathComponent(UUID().uuidString, isDirectory: true)
        var published: URL?
        do {
            try Self.makePrivateDirectory(staging)
            let expected = try await expectedDigest(descriptor, asset: asset, release: release)
            progress(.downloading)
            let archive = staging.appendingPathComponent("download")
            let downloaded = try await download(asset, maximumBytes: Self.maximumDownloadBytes, destination: archive)
            progress(.verifying)
            guard downloaded.sha256 == expected else { throw HelperUpdateError.checksumMismatch }
            let tree = staging.appendingPathComponent("tree", isDirectory: true)
            let relative = try await unpack(archive, payload: wanted.payload, into: tree)
            let treeDigest = try HelperArchive.validateTree(tree)
            let executable = tree.appendingPathComponent(relative)
            let signature = try signatureValidator.validate(executable)
            try await smokeTest(executable, descriptor, expected: release.version)
            guard let digest = HelperComponentStore.sha256(of: executable) else { throw HelperUpdateError.storage }

            progress(.installing)
            let destination = paths.versions(name).appendingPathComponent(release.version, isDirectory: true)
            if FileManager.default.fileExists(atPath: destination.path) { HelperArchive.remove(destination) }
            do { try BackendFilePublication.moveExclusively(tree, to: destination) } catch { throw HelperUpdateError.storage }
            published = destination
            let installation = HelperComponentState.Installation(
                version: release.version, relativeExecutable: relative, sha256: digest, treeSHA256: treeDigest,
                installedAt: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)), teamID: signature.teamID, asset: asset.name)
            var next = state
            if let active = state.active, active.version != release.version { next.previous = active }
            next.active = installation
            next.preferBundled = false
            next.comparedBundled = bundledIdentity
            next.bundledProbeFailures = nil
            next.probedBundled = nil
            next.latestSeen = release.version
            try Self.write(next, name: name, paths: paths)
            published = nil
            HelperArchive.remove(staging)
            prune(name, keeping: next)
            return installation
        } catch {
            if let published { HelperArchive.remove(published) }
            HelperArchive.remove(staging)
            throw error
        }
    }

    /// Swaps the active and previous installations.
    public func rollback(_ name: String) throws {
        try prepareDirectories(name)
        let lock = try ComponentLock(paths.lock(name))
        defer { lock.release() }
        guard var state = HelperComponentStore.state(for: name, paths: paths), let previous = state.previous,
              HelperComponentStore.verifiedExecutable(previous, name: name, paths: paths) != nil else { throw HelperUpdateError.nothingToRollBack }
        state.previous = state.active
        state.active = previous
        state.preferBundled = false
        try Self.write(state, name: name, paths: paths)
    }

    /// Stops using downloaded versions; they stay on disk for a later update or rollback.
    public func useBundled(_ name: String) throws {
        try prepareDirectories(name)
        let lock = try ComponentLock(paths.lock(name))
        defer { lock.release() }
        var state = HelperComponentStore.state(for: name, paths: paths) ?? HelperComponentState()
        state.preferBundled = true
        try Self.write(state, name: name, paths: paths)
    }

    // MARK: Steps

    private func expectedDigest(_ descriptor: HelperComponentDescriptor, asset: HelperRelease.Asset, release: HelperRelease) async throws -> String {
        let expected: String
        switch descriptor.checksum {
        case .sumsFile(let fileName):
            guard let file = release.asset(named: fileName) else { throw HelperUpdateError.checksumUnavailable }
            let response = try await download(file, maximumBytes: 64 * 1024, destination: nil)
            if let digest = file.sha256, digest != response.sha256 { throw HelperUpdateError.checksumMismatch }
            expected = try HelperChecksum.digest(in: String(decoding: response.data, as: UTF8.self), for: asset.name)
        case .sidecar(let suffix):
            guard let file = release.asset(named: asset.name + suffix) else { throw HelperUpdateError.checksumUnavailable }
            let response = try await download(file, maximumBytes: 64 * 1024, destination: nil)
            if let digest = file.sha256, digest != response.sha256 { throw HelperUpdateError.checksumMismatch }
            expected = try HelperChecksum.digest(in: String(decoding: response.data, as: UTF8.self), for: asset.name, allowBare: true)
        }
        if let digest = asset.sha256, digest != expected { throw HelperUpdateError.checksumMismatch }
        return expected
    }

    private func download(_ asset: HelperRelease.Asset, maximumBytes: Int, destination: URL?) async throws -> BoundedHTTPTransfer.Response {
        guard asset.url.scheme?.lowercased() == "https", let host = asset.url.host?.lowercased(), endpoints.downloadHosts.contains(host),
              asset.size > 0, asset.size <= maximumBytes else { throw HelperUpdateError.downloadRejected }
        var request = URLRequest(url: asset.url)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let response = try await transfer(request, maximumBytes: asset.size, redirects: .httpsHosts(endpoints.downloadHosts, maximum: 5),
                                          destination: destination, timeout: 60)
        guard (200...299).contains(response.http.statusCode) else { throw HelperUpdateError.releaseUnavailable(response.http.statusCode) }
        guard response.byteCount == asset.size else { throw HelperUpdateError.downloadRejected }
        return response
    }

    private func transfer(_ request: URLRequest, maximumBytes: Int, redirects: BoundedHTTPTransfer.RedirectPolicy,
                          destination: URL? = nil, timeout: TimeInterval) async throws -> BoundedHTTPTransfer.Response {
        do {
            return try await BoundedHTTPTransfer(configuration: endpoints.configuration(timeout: timeout), maximumBytes: maximumBytes,
                                                 redirects: redirects, destination: destination).run(request)
        } catch let error as BoundedHTTPTransfer.TransferError {
            throw HelperUpdateError.transfer(error)
        }
    }

    /// Returns the executable's path relative to `tree`.
    private func unpack(_ archive: URL, payload: HelperComponentDescriptor.Payload, into tree: URL) async throws -> String {
        switch payload {
        case .raw(let executable):
            guard HelperComponentStore.isSafeRelativePath(executable), !executable.contains("/") else { throw HelperUpdateError.unsafeArchive }
            try Self.makePrivateDirectory(tree)
            let target = tree.appendingPathComponent(executable)
            guard rename(archive.path, target.path) == 0, chmod(target.path, 0o755) == 0 else { throw HelperUpdateError.storage }
            return executable
        case .zip(let candidates):
            try HelperArchive.prescan(archive)
            try Self.makePrivateDirectory(tree)
            let result: BackendProcess.Result
            do {
                result = try await BackendProcess.run(executable: URL(fileURLWithPath: "/usr/bin/ditto"),
                                                      arguments: ["-x", "-k", archive.path, tree.path], timeout: 300, outputLimit: 64 * 1024)
            } catch is CancellationError { throw CancellationError()
            } catch { throw HelperUpdateError.unsafeArchive }
            guard result.status == 0 else { throw HelperUpdateError.unsafeArchive }
            for candidate in candidates where HelperComponentStore.isSafeRelativePath(candidate) {
                let path = tree.appendingPathComponent(candidate).path
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
                guard info.st_mode & (S_ISUID | S_ISGID) == 0 else { throw HelperUpdateError.unsafeArchive }
                guard chmod(path, 0o755) == 0 else { throw HelperUpdateError.storage }
                return candidate
            }
            throw HelperUpdateError.executableMissing
        }
    }

    private func smokeTest(_ executable: URL, _ descriptor: HelperComponentDescriptor, expected: String) async throws {
        let result: BackendProcess.Result
        do {
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-helper-probe-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: temp) }
            result = try await BackendProcess.run(executable: executable, arguments: descriptor.versionArguments, timeout: 30, outputLimit: 64 * 1024,
                                                  environment: ["PATH": "/usr/bin:/bin", "HOME": temp.path, "TMPDIR": temp.path, "LC_ALL": "C"])
        } catch is CancellationError { throw CancellationError()
        } catch { throw HelperUpdateError.smokeTestFailed }
        guard result.status == 0 else { throw HelperUpdateError.smokeTestFailed }
        guard let reported = HelperVersion.parse(output: result.stdout), HelperVersion.compare(reported, expected) == .orderedSame else {
            throw HelperUpdateError.versionMismatch
        }
    }

    private func version(of executable: URL?, _ descriptor: HelperComponentDescriptor) async -> String? {
        guard let executable,
              let result = try? await BackendProcess.run(executable: executable, arguments: descriptor.versionArguments, timeout: 15, outputLimit: 64 * 1024),
              result.status == 0 else { return nil }
        return HelperVersion.parse(output: result.stdout)
    }

    // MARK: Storage

    private func record(_ name: String, _ change: (inout HelperComponentState) -> Void) {
        guard (try? prepareDirectories(name)) != nil, let lock = try? ComponentLock(paths.lock(name)) else { return }
        defer { lock.release() }
        var state = HelperComponentStore.state(for: name, paths: paths) ?? HelperComponentState()
        change(&state)
        try? Self.write(state, name: name, paths: paths)
    }

    private func prepareDirectories(_ name: String) throws {
        guard HelperComponentCatalog.names.contains(name) else { throw HelperUpdateError.storage }
        for directory in [paths.root, paths.component(name), paths.versions(name), paths.staging(name)] {
            try Self.makePrivateDirectory(directory)
        }
    }

    private func clearStaging(_ name: String) {
        let staging = paths.staging(name)
        for entry in (try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? [] {
            HelperArchive.remove(staging.appendingPathComponent(entry))
        }
    }

    private func prune(_ name: String, keeping state: HelperComponentState) {
        let keep = Set([state.active?.version, state.previous?.version].compactMap { $0 })
        let versions = paths.versions(name)
        for entry in (try? FileManager.default.contentsOfDirectory(atPath: versions.path)) ?? [] where !keep.contains(entry) {
            HelperArchive.remove(versions.appendingPathComponent(entry))
        }
    }

    static func makePrivateDirectory(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { throw HelperUpdateError.storage }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw HelperUpdateError.storage }
        if info.st_mode & 0o077 != 0 { chmod(url.path, 0o700) }
    }

    /// Writes a 0600 temporary file next to state.json and renames it into place.
    static func write(_ state: HelperComponentState, name: String, paths: HelperComponentPaths) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(state) else { throw HelperUpdateError.storage }
        let temporary = paths.component(name).appendingPathComponent(".state-" + UUID().uuidString + ".tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HelperUpdateError.storage }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch { unlink(temporary.path); throw HelperUpdateError.storage }
        guard rename(temporary.path, paths.state(name).path) == 0 else { unlink(temporary.path); throw HelperUpdateError.storage }
    }
}

/// An exclusive, non-blocking flock per component, which also serialises separate
/// open file descriptions inside one process.
private final class ComponentLock {
    private var descriptor: Int32
    init(_ url: URL) throws {
        descriptor = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw HelperUpdateError.storage }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { close(descriptor); descriptor = -1; throw HelperUpdateError.busy }
    }
    func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN); close(descriptor); descriptor = -1
    }
}
