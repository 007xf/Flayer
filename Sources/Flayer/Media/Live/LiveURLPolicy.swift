import Foundation
import Darwin

public enum LiveURLPolicy {
    public static let platformDomains: [LivePlatform: [String]] = [
        .twitch: ["twitch.tv"], .youtube: ["youtube.com", "youtu.be"],
        .bilibili: ["bilibili.com", "b23.tv", "bili2233.cn"], .douyu: ["douyu.com"],
        .huya: ["huya.com"], .douyin: ["douyin.com", "iesdouyin.com"], .kick: ["kick.com"]
    ]
    private static let mediaExtensions: Set<String> = [
        "m3u8", "mpd", "mp4", "m4v", "mov", "mkv", "webm", "flv", "ts", "mp3", "aac", "m4a", "ogg", "wav", "flac"
    ]

    /// `text` is one address (whole-text validation: stray lines or control characters are refused); text that may
    /// carry more than an address goes through `LinkExtractor` first.
    public static func classify(_ text: String) throws -> LiveInput {
        let url = try validatedURL(text)
        if mediaExtensions.contains(url.pathExtension.lowercased()) { return .directMedia(url) }
        let host = (url.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        for platform in LivePlatform.allCases {
            // Any page of a platform's domains: live room, video page or short link (`LinkClassifier` tells which).
            if platformDomains[platform, default: []].contains(where: { matches(host: host, domain: $0) }) {
                return .webpage(url, platform)
            }
        }
        throw LiveResolverError.unsupportedPlatform
    }

    public static func matches(host: String, domain: String) -> Bool {
        let host = host.lowercased(), domain = domain.lowercased()
        return host == domain || host.hasSuffix("." + domain)
    }

    /// Input and extractor results share validation. This is not a network sandbox:
    /// DNS rebinding and helper/HTTP redirects need an egress proxy for full SSRF isolation.
    public static func validatedURL(_ text: String) throws -> URL {
        guard text.utf8.count <= 16_384,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !text.contains("\\"),
              let components = URLComponents(string: text.trimmingCharacters(in: .whitespaces)),
              let url = components.url, let rawHost = components.host, !rawHost.isEmpty else {
            throw LiveResolverError.invalidURL
        }
        guard let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            throw LiveResolverError.unsupportedScheme
        }
        guard components.user == nil, components.password == nil else { throw LiveResolverError.credentialsNotAllowed }
        guard components.port.map({ (1...65535).contains($0) }) ?? true else { throw LiveResolverError.invalidURL }
        let decoded = text.removingPercentEncoding ?? text
        guard !decoded.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw LiveResolverError.invalidURL
        }
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !isPrivateOrAmbiguous(host: host) else { throw LiveResolverError.privateHostNotAllowed }
        return url
    }

    private static func isPrivateOrAmbiguous(host: String) -> Bool {
        if host.isEmpty || host == "localhost" || ["localhost", "local", "internal", "home", "lan"].contains(where: { host.hasSuffix("." + $0) }) { return true }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            let parts = host.split(separator: ".").compactMap { Int($0) }
            guard parts.count == 4 else { return true }
            return parts[0] == 0 || parts[0] == 10 || parts[0] == 127 || parts[0] >= 224
                || (parts[0] == 169 && parts[1] == 254) || (parts[0] == 172 && (16...31).contains(parts[1]))
                || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 100 && (64...127).contains(parts[1]))
                || (parts[0] == 198 && (18...19).contains(parts[1]))
        }
        // Reject IPv6 literals and non-canonical numeric forms rather than letting
        // helpers disagree about IPv4-mapped IPv6, octal, hex, or integer addresses.
        if host.contains(":") || host.contains("%") || host.hasPrefix("0x") { return true }
        if host.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "0123456789.").contains($0) }) { return true }
        return !host.contains(".")
    }

    public static func transport(for url: URL, hint: String = "") -> LiveTransport {
        let hint = hint.lowercased()
        if hint.contains("hls") || hint.contains("m3u8") || url.pathExtension.lowercased() == "m3u8" { return .hls }
        if hint.contains("dash") || url.pathExtension.lowercased() == "mpd" { return .dash }
        if hint.contains("flv") || url.pathExtension.lowercased() == "flv" { return .flv }
        return .http
    }

    static func safeHeaders(_ raw: Any?) throws -> [String: String] {
        guard let raw else { return [:] }
        guard let headers = raw as? [String: String], headers.count <= 64 else { throw LiveResolverError.invalidURL }
        var clean: [String: String] = [:]
        let tokenCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-.^_`|~")
        for (key, value) in headers {
            guard !key.isEmpty, key.unicodeScalars.allSatisfy({ tokenCharacters.contains($0) }),
                  value.utf8.count <= 8192, !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw LiveResolverError.invalidURL
            }
            // Transport framing belongs to URLSession/AVFoundation, never remote metadata.
            if ["host", "content-length", "transfer-encoding", "connection"].contains(key.lowercased()) { continue }
            clean[key] = value
        }
        return clean
    }
}
