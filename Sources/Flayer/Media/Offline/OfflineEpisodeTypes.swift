import CryptoKit
import Foundation

/// This scope is an explicit user decision for a personal server that permits full-file exports.
/// Possession of a playback URL, VOD entry, subscription or an account is never a download grant.
public enum OfflineExportPermission: Sendable { case playbackOnly, clearPersonalFileExport }
public enum OfflineEpisodeError: String, Error, Equatable, Sendable {
    case disabled, invalidPolicy, permissionRequired, unsupported, unknownCurrent, ambiguousIdentity
    case identityUnavailable, identityChanged, partialResponse, httpDenied, transferFailed, corruptAsset
    case quota, busy, pinnedOrPlaying, notFound, storeUnavailable, captionInvalid, cancelled
}

extension OfflineEpisodeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .disabled: return FL("离线预取未开启")
        case .invalidPolicy: return FL("离线预取设置无效")
        case .permissionRequired: return FL("请先允许此服务器导出个人文件")
        case .unsupported: return FL("此来源或文件不支持离线预取")
        case .unknownCurrent: return FL("播放队列中找不到当前集")
        case .ambiguousIdentity: return FL("无法唯一确定要预取的剧集")
        case .identityUnavailable: return FL("无法验证离线文件的版本")
        case .identityChanged: return FL("读取期间源文件已更改")
        case .partialResponse: return FL("服务器未返回完整文件")
        case .httpDenied: return FL("服务器拒绝导出此文件")
        case .transferFailed: return FL("离线文件传输失败")
        case .corruptAsset: return FL("离线文件已损坏或被替换")
        case .quota: return FL("离线配额或磁盘可用空间不足")
        case .busy: return FL("离线预取或存储正忙")
        case .pinnedOrPlaying: return FL("此集已固定或正在播放，无法移除或替换")
        case .notFound: return FL("找不到离线项目")
        case .storeUnavailable: return FL("离线存储不可用")
        case .captionInvalid: return FL("所选离线字幕无效")
        case .cancelled: return FL("已取消离线预取")
        }
    }
}

func offlineHash(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

public struct OfflineEpisodePolicy: Codable, Equatable, Sendable {
    /// 0 means off, including a new installation. Limits are enforced even for decoded values.
    public let nextCount: Int
    public let includeSelectedCaptions: Bool
    public init(nextCount: Int = 0, includeSelectedCaptions: Bool = false) {
        self.nextCount = nextCount; self.includeSelectedCaptions = includeSelectedCaptions
    }
    var valid: Bool { (0...12).contains(nextCount) }
}
public struct OfflineEpisodeLimits: Sendable {
    public let quotaBytes: Int, perFileBytes: Int, minimumFreeBytes: Int
    public init(quotaBytes: Int = 20 * 1_073_741_824, perFileBytes: Int = 8 * 1_073_741_824,
                minimumFreeBytes: Int = 256 * 1_048_576) {
        self.quotaBytes = quotaBytes; self.perFileBytes = perFileBytes; self.minimumFreeBytes = minimumFreeBytes
    }
    static let maximum = 512 * 1_073_741_824, captionMax = 4 * 1_048_576, entries = 4_096
    var valid: Bool { quotaBytes > 0 && quotaBytes <= Self.maximum && perFileBytes > 0 && perFileBytes <= Self.maximum && (0...Self.maximum).contains(minimumFreeBytes) }
}

public struct OfflineEpisodeRef: Hashable, Sendable {
    public let mediaID: Int64, url: URL
    public init(mediaID: Int64, url: URL) { self.mediaID = mediaID; self.url = url }
}

public enum OfflineEpisodeQueue {
    /// Reuse the exact queue built for Home/Title Detail, not a natural sort or guessed episode counter.
    /// Refuse unknown/ambiguous IDs instead of attributing a cached file to the wrong episode.
    public static func rows(in title: TitleDetailLocal, playing url: URL, missing: Set<Int64> = [],
                            drives: any RemoteDriveResolving = RemoteDriveRegistry.live) throws -> [OfflineEpisodeRef] {
        guard title.kind == .series, title.film(forURL: url) == nil else { throw OfflineEpisodeError.unsupported }
        let ordered = TitleDetailQueueBuilder.sources(for: title, targetURL: url, missing: missing, drives: drives)
        var lookup: [URL: Int64] = [:]
        func record(_ url: URL, _ id: Int64) throws {
            let key = url.isFileURL ? url.standardizedFileURL : url
            if let old = lookup[key], old != id { throw OfflineEpisodeError.ambiguousIdentity }
            lookup[key] = id
        }
        for file in title.files + title.seasons.flatMap(\.episodes) + title.relatedSeries.flatMap(\.episodes) {
            try record(file.url, file.id)
            for alternate in file.alternateSources { try record(alternate.url, alternate.id) }
        }
        return try ordered.map { source in
            guard let id = lookup[source.url.isFileURL ? source.url.standardizedFileURL : source.url] else {
                throw OfflineEpisodeError.ambiguousIdentity
            }
            return OfflineEpisodeRef(mediaID: id, url: source.url)
        }
    }
}

public struct OfflineEpisodeIdentity: Hashable, Codable, Sendable {
    public let source: String, locator: String
    /// The original positive media.id, never the cache path. Persist progress/favorites against this identity.
    public let mediaID: Int64
}
public enum OfflineEpisodeOutcome: Equatable, Sendable {
    case ready(OfflineEpisodeIdentity), alreadyReady(OfflineEpisodeIdentity), skipped(Int64, OfflineEpisodeError)
}
public enum OfflineEpisodeEvent: Sendable {
    case started(UUID, selected: Int), transferring(UUID, OfflineEpisodeIdentity), result(UUID, OfflineEpisodeOutcome), finished(UUID)
}
public struct OfflinePlaybackLease: Sendable {
    public let id: UUID, identity: OfflineEpisodeIdentity, mediaURL: URL, subtitleURL: URL?
}

/// Strong ETag+size or a provider-declared SHA-256+size. Weak validators and dates alone do not
/// establish that a completed response is the file the user selected.
public struct OfflineFileVersion: Sendable {
    public let bytes: Int, etag: String?, sha256: String?
    public init(bytes: Int, strongETag: String? = nil, sha256: String? = nil) throws {
        guard bytes > 0, bytes <= OfflineEpisodeLimits.maximum else { throw OfflineEpisodeError.identityUnavailable }
        if let tag = strongETag {
            guard tag.utf8.count >= 2, tag.utf8.count <= 256, tag.first == "\"", tag.last == "\"",
                  tag.dropFirst().dropLast().utf8.allSatisfy({ $0 == 0x21 || (0x23...0x7e).contains($0) }) else {
                throw OfflineEpisodeError.identityUnavailable
            }
        }
        let hash = sha256?.lowercased()
        if let hash, hash.count != 64 || !hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
            throw OfflineEpisodeError.identityUnavailable
        }
        guard strongETag != nil || hash != nil else { throw OfflineEpisodeError.identityUnavailable }
        self.bytes = bytes; self.etag = strongETag; self.sha256 = hash
    }
}

public struct OfflinePersonalFileSource: Sendable {
    public let scope: String, root: URL
    let versionLookup: @Sendable (URL) async throws -> OfflineFileVersion
    let configuration: @Sendable () -> URLSessionConfiguration
    let authorize: @Sendable (URL) throws -> String?
    /// Saved-server sources are revocable. Standalone explicit grants retain their existing lifetime.
    let permissionIsCurrent: @Sendable () -> Bool
    private(set) weak var savedGrant: OfflineWebDAVGrant?
    static let mediaExtensions: Set<String> = ["mp4", "m4v", "mov", "mkv", "webm"]
    static let captionExtensions: Set<String> = ["srt", "vtt"]

    public init(id: UUID, savedDirectory: URL, permission: OfflineExportPermission,
                version: @escaping @Sendable (URL) async throws -> OfflineFileVersion,
                authorization: @escaping @Sendable (URL) throws -> String? = { _ in nil }) throws {
        try self.init(id: id, savedDirectory: savedDirectory, permission: permission, version: version,
                      authorization: authorization, configuration: { .ephemeral })
    }
    init(id: UUID, savedDirectory: URL, permission: OfflineExportPermission,
         version: @escaping @Sendable (URL) async throws -> OfflineFileVersion,
         authorization: @escaping @Sendable (URL) throws -> String?,
         configuration: @escaping @Sendable () -> URLSessionConfiguration) throws {
        guard permission == .clearPersonalFileExport else { throw OfflineEpisodeError.permissionRequired }
        guard Self.clean(savedDirectory), !WebDAVClient.hasEncodedSeparatorOrDot(savedDirectory) else { throw OfflineEpisodeError.unsupported }
        let root = WebDAVClient.directoryURL(savedDirectory)
        self.scope = offlineHash(id.uuidString + "|" + root.absoluteString)
        self.root = root; self.versionLookup = version; self.configuration = configuration; self.authorize = authorization
        self.permissionIsCurrent = { true }
    }
    /// A saved account has a stronger identity than a bare WebDAV root, even with a reused server ID.
    init(saved source: Self, binding: String, isCurrent: @escaping @Sendable () -> Bool, grant: OfflineWebDAVGrant) {
        scope = offlineHash("saved-webdav|" + source.scope + "|" + binding)
        root = source.root
        versionLookup = source.versionLookup
        configuration = source.configuration
        authorize = source.authorize
        permissionIsCurrent = isCurrent
        savedGrant = grant
    }
    static func clean(_ u: URL) -> Bool {
        guard let c = URLComponents(url: u, resolvingAgainstBaseURL: false), let host = c.host, !host.isEmpty,
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              !c.percentEncodedPath.lowercased().contains("%25"), !c.percentEncodedPath.contains("\\") else { return false }
        return c.scheme?.lowercased() == "https" || (c.scheme?.lowercased() == "http" &&
            ["127.0.0.1", "::1", "[::1]"].contains(host.lowercased()))
    }
    /// Pure local preflight. No request, keychain read or file access.
    public func isEligible(_ ref: OfflineEpisodeRef) -> Bool {
        do { try check(ref); return true } catch { return false }
    }
    /// Only genuine title-page placeholders pass presentation/plan preflight. Identities on disk always require a positive row.
    func check(_ ref: OfflineEpisodeRef, allowingPageID: Bool = false) throws {
        guard permissionIsCurrent() else { throw OfflineEpisodeError.permissionRequired }
        guard ref.mediaID > 0 || (allowingPageID && ref.mediaID == TitleDetailFile.ephemeralID(for: ref.url)),
              !ref.url.hasDirectoryPath, Self.clean(ref.url),
              WebDAVClient.isInside(ref.url, base: root),
              WebDAVClient.pathComponents(ref.url).count > WebDAVClient.pathComponents(root).count,
              Self.mediaExtensions.contains(ref.url.pathExtension.lowercased()) else { throw OfflineEpisodeError.unsupported }
    }
    func get(_ u: URL, version: OfflineFileVersion, destination: URL) async throws -> String {
        guard permissionIsCurrent() else { throw OfflineEpisodeError.permissionRequired }
        var request = URLRequest(url: u)
        request.httpMethod = "GET"; request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let etag = version.etag { request.setValue(etag, forHTTPHeaderField: "If-Match") }
        if let authorization = try authorize(u) {
            guard u.scheme?.lowercased() == "https" else { throw OfflineEpisodeError.permissionRequired }
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        let config = BoundedHTTPTransfer.hardenedConfiguration(configuration(), timeout: 45)
        // Respect the app's configured proxy; its normal credential/plain-HTTP policy still applies.
        WebDAVClient.applyProxy(WebDAVClient.proxyURL, to: config, for: request)
        let transfer = BoundedHTTPTransfer(configuration: config, maximumBytes: version.bytes, redirects: .refuse,
                                           destination: destination)
        let answer: BoundedHTTPTransfer.Response
        do { answer = try await transfer.run(request) }
        catch is CancellationError { throw CancellationError() }
        catch BoundedHTTPTransfer.TransferError.tooLarge { throw OfflineEpisodeError.identityChanged }
        catch { throw OfflineEpisodeError.transferFailed }
        let http = answer.http
        if http.statusCode == 401 || http.statusCode == 403 { throw OfflineEpisodeError.httpDenied }
        if http.statusCode == 412 { throw OfflineEpisodeError.identityChanged }
        guard http.statusCode == 200, http.url == u, http.value(forHTTPHeaderField: "Content-Range") == nil,
              http.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true,
              (http.value(forHTTPHeaderField: "Content-Length").map { Int($0) == version.bytes } ?? true),
              answer.byteCount == version.bytes else { throw OfflineEpisodeError.partialResponse }
        guard version.etag.map({ http.value(forHTTPHeaderField: "ETag") == $0 }) ?? true,
              version.sha256.map({ $0 == answer.sha256 }) ?? true else { throw OfflineEpisodeError.identityChanged }
        if let mime = http.mimeType?.lowercased(), !(mime.hasPrefix("video/") || mime == "application/octet-stream" ||
            mime == "binary/octet-stream" || mime == "application/x-matroska") { throw OfflineEpisodeError.unsupported }
        return answer.sha256
    }

    /// Uses the saved personal WebDAV client's own scoped authorization/configuration.
    public static func personalWebDAV(id: UUID, client: WebDAVClient, permission: OfflineExportPermission) throws -> Self {
        try client.offlinePersonalSource(id: id, permission: permission)
    }
}

/// A bounded, opt-in UI label only. Do not infer it from a URL, file name or opaque series key.
func offlineDisplayTitle(_ raw: String?) -> String? {
    guard let raw, raw.utf8.count <= 192,
          let label = CinemaMetadata.text(raw),
          label.rangeOfCharacter(from: .controlCharacters) == nil,
          label.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\?@&#=%")) == nil,
          label.range(of: #"(?i)^(?:file|https?|data|smb|webdav|blob):"#, options: .regularExpression) == nil
    else { return nil }
    return label
}
