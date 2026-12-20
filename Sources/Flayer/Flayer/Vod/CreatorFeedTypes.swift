import Foundation
import CryptoKit

/// Non-sensitive errors: never attach a request, response, third-party XML or URL.
enum CreatorFeedError: String, Error, Codable, Equatable, Sendable {
    case disabled, invalidName, invalidURL, duplicate, limit, notFound, noAction, notPlayable
    case invalidXML, unsupportedFeed, tooLarge, busy, stale, network, timeout, redirect, invalidResponse, storage
    case httpFailure, cannotOpen, privateDiagnostics
    case sourceDisabled, authorizationRequired, offline, tls, missing, accessDenied, rateLimited, robotsDenied, cooldown, reviewCandidate
}

struct CreatorListing: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
}
/// Input provenance, NOT a health check, identity assertion, or recovery authorization.
enum CreatorFeedProvenance: Sendable { case userProvidedUnverified }
struct CreatorFeedListing: Identifiable, Equatable, Sendable {
    /// All current sources are entered by the user. Parsing a feed does not verify its publisher.
    var provenance: CreatorFeedProvenance { .userProvidedUnverified }
    let id: UUID
    let name: String
    let itemCount: Int
}
struct CreatorItemListing: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let date: Date?
    let hasMedia: Bool
    let canOpenOriginal: Bool
    var isRead = false
    var route: CreatorPublicationRoute? = nil
}
struct CreatorRefresh: Equatable, Sendable {
    let notModified: Bool
    let inserted: Int
    let total: Int
}
enum CreatorAction: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    case website(URL)
    case media(URL, title: String, original: URL?)
    var description: String { "CreatorAction(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

enum CreatorFeedInput {
    static let maxBody = 2 * 1024 * 1024, maxEntries = 512, maxRemembered = 128
    static func name(_ text: String) throws -> String {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.utf8.count <= 256, !s.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw CreatorFeedError.invalidName
        }
        return s
    }
    /// Only a pasted subscription is fetched; no fetched page is followed while parsing. Self-hosted HTTP(S) is supported.
    static func url(_ text: String, base: URL? = nil, isFeed: Bool = false) -> URL? {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.utf8.count <= 8192, !s.contains("\\"),
              !s.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let decoded = s.removingPercentEncoding, !decoded.contains("\\"),
              !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let u = URL(string: s, relativeTo: base)?.absoluteURL, u.absoluteString.utf8.count <= 8192,
              var c = URLComponents(url: u, resolvingAgainstBaseURL: false),
              let scheme = c.scheme?.lowercased(), ["http", "https"].contains(scheme),
              c.user == nil, c.password == nil, let host = c.host, !host.isEmpty,
              let range = u.absoluteString.range(of: "://") else { return nil }
        let authority = u.absoluteString[range.upperBound...].prefix { !"/?#".contains($0) }
        guard !authority.isEmpty, !authority.contains("%"), !authority.contains("@"), !authority.contains("\\") else { return nil }
        let rest: Substring
        if authority.first == "[" {
            guard let i = authority.firstIndex(of: "]") else { return nil }
            rest = authority[authority.index(after: i)...]
        } else { rest = authority.firstIndex(of: ":").map { authority[$0...] } ?? authority[authority.endIndex...] }
        if !rest.isEmpty {
            let digits = rest.dropFirst()
            guard rest.first == ":", (1...5).contains(digits.utf8.count),
                  digits.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int(digits), (1...65535).contains(n), c.port == n else { return nil }
        }
        if isFeed { c.fragment = nil }
        return c.url
    }
    static func addressKey(_ u: URL) -> String {
        guard var c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return u.absoluteString }
        c.scheme = c.scheme?.lowercased(); c.host = c.host?.lowercased(); c.fragment = nil
        if (c.scheme == "https" && c.port == 443) || (c.scheme == "http" && c.port == 80) { c.port = nil }
        if c.percentEncodedPath.isEmpty { c.percentEncodedPath = "/" }
        return c.string ?? u.absoluteString
    }
    static func playable(_ u: URL, mime raw: String?) -> Bool {
        let mime = raw?.lowercased().split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if mime.hasPrefix("audio/") || mime.hasPrefix("video/") { return true }
        if ["application/vnd.apple.mpegurl","application/x-mpegurl","application/dash+xml","application/ogg","application/mp4"].contains(mime) { return true }
        guard mime.isEmpty || mime == "application/octet-stream" || mime == "binary/octet-stream" else { return false }
        let ext = u.pathExtension.lowercased()
        return ext == "mpd" || ext == "m3u8" || (PlaylistStore.isMediaFile(u) && !PlaylistStore.playlistExtensions.contains(ext))
    }
    private static let lowercaseHex = Array("0123456789abcdef".utf8)
    static func hash(_ s: String) -> String {
        let digest = SHA256.hash(data: Data(s.utf8))
        var bytes = [UInt8](); bytes.reserveCapacity(SHA256.byteCount * 2)
        for b in digest {
            bytes.append(lowercaseHex[Int(b >> 4)])
            bytes.append(lowercaseHex[Int(b & 0x0f)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
    static func validator(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= 512,
              value.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
        return value
    }
}

struct CreatorFeedItem: Codable, Sendable {
    var id: String
    var title: String
    var date: Date?
    var original: URL?
    var media: URL?
    // Older caches have no per-item provenance; a feed's last route cannot fill this in.
    var route: CreatorPublicationRoute? = nil
    var listing: CreatorItemListing {
        .init(id: id, title: title, date: date, hasMedia: media != nil, canOpenOriginal: original != nil, route: route)
    }
}
