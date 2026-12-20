import CryptoKit
import Foundation

/// A version of a single remote file. The original paths and addresses are only used
/// to compute hashes, so an entry need not retain its source or signed download URL.
struct RemoteCacheIdentity: Hashable, Sendable {
    enum Kind: String, Sendable { case drive, webRendition, directURL }

    enum Validator: Hashable, Sendable {
        case etag(String)
        case lastModified(Date)
        /// A version the caller vouches for instead of an HTTP validator: a drive's own metadata
        /// (its ETag or modification time read by PROPFIND, which a CDN redirect target does not
        /// repeat), or a web resolver's rendition (page + format id, with the exact length in the
        /// identity) whose CDN sends no validator. It is never compared with response headers;
        /// every upstream response is still checked against the identity's total length.
        case declared(String)

        fileprivate var digest: String? {
            switch self {
            case .etag(let value):
                let tag = value.trimmingCharacters(in: .whitespacesAndNewlines)
                // Weak tags establish semantic equivalence only, not byte equivalence.
                guard !tag.isEmpty, !tag.lowercased().hasPrefix("w/") else { return nil }
                return RemoteCacheIdentity.hash(["etag", tag])
            case .lastModified(let date):
                let seconds = date.timeIntervalSince1970
                guard seconds.isFinite else { return nil }
                return RemoteCacheIdentity.hash(["last-modified", String(seconds.bitPattern)])
            case .declared(let value):
                let version = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !version.isEmpty else { return nil }
                return RemoteCacheIdentity.hash(["declared", version])
            }
        }

        /// `nil` means the response did not supply a comparable validator.
        func matches(etag: String?, lastModified: Date?) -> Bool? {
            switch self {
            case .etag: return etag.map { Validator.etag($0).digest == digest && digest != nil }
            case .lastModified(let date):
                // HTTP dates have one-second precision, while drive metadata can be finer.
                return lastModified.map { floor($0.timeIntervalSince1970) == floor(date.timeIntervalSince1970) }
            case .declared: return nil
            }
        }

        /// True when this validator came from an ETag (direct or drive-declared `etag:...`).
        var isETag: Bool {
            switch self {
            case .etag: return true
            case .declared(let value): return value.hasPrefix("etag:")
            case .lastModified: return false
            }
        }
    }

    let kind: Kind
    let key: String
    let totalLength: Int64?
    let validator: Validator?
    /// Include only a display label independently known to contain no secrets or address.
    let label: String?
    let isCacheable: Bool
    let sourceKey: String
    let validatorDigest: String?
    /// Delivery services with an explicit range contract must not emulate remote seeks by
    /// reading an unbounded prefix of a complete 200 response. Not persisted in cache metadata.
    private(set) var requiresRealSeek = false

    static func drive(id: String, path: String, totalLength: Int64?, validator: Validator?,
                      label: String? = nil) -> Self {
        var result = Self(kind: .drive, components: [id, path], stable: !id.isEmpty && !path.isEmpty,
             totalLength: totalLength, validator: validator, label: label)
        result.requiresRealSeek = path.hasPrefix("flayer-onedrive://")
        return result
    }

    /// Reconstructs an already-indexed cache identity from its stored digests (for cache-only reads
    /// when playback keyed the entry by ETag while the browser listing holds only path and size).
    static func stored(kind: Kind, key: String, sourceKey: String, totalLength: Int64,
                       validatorDigest: String, label: String?) -> Self {
        Self(storedKind: kind, key: key, sourceKey: sourceKey, totalLength: totalLength,
             validatorDigest: validatorDigest, label: label)
    }

    private init(storedKind: Kind, key: String, sourceKey: String, totalLength: Int64,
                 validatorDigest: String, label: String?) {
        self.kind = storedKind
        self.key = key
        self.sourceKey = sourceKey
        self.totalLength = totalLength >= 0 ? totalLength : nil
        self.validator = nil
        self.validatorDigest = validatorDigest
        self.label = label
        self.isCacheable = totalLength >= 0 && !key.isEmpty && !sourceKey.isEmpty && !validatorDigest.isEmpty
    }

    /// `pageURL` is the canonical video page, not the expiring rendition URL.
    static func webRendition(pageURL: URL, formatID: String, totalLength: Int64?, validator: Validator?,
                             label: String? = nil) -> Self {
        let canonical = canonicalAddress(pageURL)
        return Self(kind: .webRendition, components: [canonical ?? pageURL.absoluteString, formatID],
                    stable: canonical != nil && !formatID.isEmpty, totalLength: totalLength, validator: validator, label: label)
    }

    static func directURL(_ url: URL, totalLength: Int64?, validator: Validator?, label: String? = nil) -> Self {
        let canonical = canonicalAddress(url)
        return Self(kind: .directURL, components: [canonical ?? url.absoluteString], stable: canonical != nil,
                    totalLength: totalLength, validator: validator, label: label)
    }

    private init(kind: Kind, components: [String], stable: Bool, totalLength: Int64?, validator: Validator?, label: String?) {
        let length = totalLength.flatMap { $0 >= 0 ? $0 : nil }
        let digest = validator?.digest
        let sourceKey = Self.hash(["Flayer remote source v1", kind.rawValue] + components)
        self.kind = kind
        self.sourceKey = sourceKey
        self.key = Self.hash(["Flayer remote bytes v1", sourceKey, length.map(String.init) ?? "", digest ?? ""])
        self.totalLength = length
        self.validator = digest != nil ? validator : nil
        self.validatorDigest = digest
        self.label = label
        self.isCacheable = stable && length != nil && digest != nil
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }
    func hash(into hasher: inout Hasher) { hasher.combine(key) }

    private static let signatureNames: Set<String> = [
        "token", "access_token", "auth_token", "auth", "authorization", "api_key", "apikey", "password", "cookie",
        "sig", "sign", "signature", "expire", "expires", "expires_at", "expiresat", "expiry", "exp", "policy",
        "key-pair-id", "awsaccesskeyid", "googleaccessid", "hdnts", "hdnea", "__gda__", "wstime", "wssecret",
        "txtime", "txsecret", "x-emby-token", "x-mediabrowser-token", "playsessionid"
    ]
    private static let sasNames: Set<String> = ["sv", "sr", "sp", "se", "st", "spr", "si", "sip", "srt", "ss", "sig"]

    private static func canonicalAddress(_ url: URL) -> String? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        parts.scheme = scheme
        parts.host = host
        if (scheme == "https" && parts.port == 443) || (scheme == "http" && parts.port == 80) { parts.port = nil }
        if parts.percentEncodedPath.isEmpty { parts.percentEncodedPath = "/" }
        parts.user = nil
        parts.password = nil
        parts.fragment = nil
        // Forward all remaining selectors in their original encoded form and order. Servers
        // can give distinct representations to differently encoded or repeated selectors.
        let names = Set((parts.queryItems ?? []).map { $0.name.lowercased() })
        let isSAS = names.contains("sig") && (names.contains("sv") || names.contains("sr"))
        let fields = parts.percentEncodedQuery?.split(separator: "&", omittingEmptySubsequences: false).filter { field in
            let encodedName = String(field.prefix { $0 != "=" })
            let name = (encodedName.removingPercentEncoding ?? encodedName).lowercased()
            return !signatureNames.contains(name) && !name.hasPrefix("x-amz-") && !name.hasPrefix("x-goog-")
                && !(isSAS && sasNames.contains(name))
        }
        parts.percentEncodedQuery = fields.flatMap { $0.isEmpty ? nil : $0.joined(separator: "&") }
        return parts.string
    }

    private static func hash(_ components: [String]) -> String {
        var hasher = SHA256()
        for component in components {
            let bytes = Data(component.utf8)
            var length = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
            hasher.update(data: bytes)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
