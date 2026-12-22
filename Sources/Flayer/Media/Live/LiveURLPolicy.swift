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

    // Live keeps its historical rules: all IPv6/ambiguous literals are refused, and
    // documentation-only IPv4 is not treated as a local address on this path.
    private static func isPrivateOrAmbiguous(host: String) -> Bool {
        if host.isEmpty || host == "localhost" || ["localhost", "local", "internal", "home", "lan"].contains(where: { host.hasSuffix("." + $0) }) { return true }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            let range = LiteralAddressPolicy.v4(UInt32(bigEndian: ipv4.s_addr))
            return range == .local || range == .nonUnicast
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

/** Static address policy only: this does not perform DNS or replace a transport's egress controls. */
enum LiteralAddressPolicy {
    enum Kind { case global, local, nonUnicast, reserved, ambiguous }

    static func v4(_ address: UInt32) -> Kind {
        let a = address >> 24, b = (address >> 16) & 255, c = (address >> 8) & 255
        if a == 0 || a >= 224 { return .nonUnicast }
        if a == 10 || a == 127 ||
            (a == 169 && b == 254) || (a == 172 && (16...31).contains(b)) ||
            (a == 192 && b == 168) || (a == 100 && (64...127).contains(b)) ||
            (a == 198 && (18...19).contains(b)) { return .local }
        if (a == 192 && ((b == 0 && (c == 0 || c == 2)) || (b == 88 && c == 99))) ||
            (a == 198 && b == 51 && c == 100) || (a == 203 && b == 0 && c == 113) { return .reserved }
        return .global
    }

    static func kind(_ raw: String?) -> Kind {
        guard var host = raw?.lowercased(), !host.isEmpty else { return .ambiguous }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return .ambiguous }
        if host == "localhost" || host.hasSuffix(".localhost") { return .local }
        var v = in_addr()
        if host.contains(":") {
            let literal = String(host.prefix { $0 != "%" })
            var v6 = in6_addr()
            guard inet_pton(AF_INET6, literal, &v6) == 1 else { return .ambiguous }
            let octets = withUnsafeBytes(of: &v6) { Array($0) }
            func embedded(_ start: Int) -> Kind {
                v4(octets[start..<(start + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
            }
            if octets[..<10].allSatisfy({ $0 == 0 }) && octets[10] == 255 && octets[11] == 255 { return embedded(12) }
            if octets[..<12].allSatisfy({ $0 == 0 }) {
                return octets[..<15].allSatisfy({ $0 == 0 }) && octets[15] == 1 ? .local : .reserved
            }
            if octets.starts(with: [0x00,0x64,0xff,0x9b]) && octets[4..<12].allSatisfy({ $0 == 0 }) { return embedded(12) }
            if octets.starts(with: [0x20,0x02]) { return embedded(2) }
            if (octets[0] & 0xfe) == 0xfc || (octets[0] == 0xfe && (octets[1] & 0xc0) == 0x80) { return .local }
            if (octets[0] & 0xe0) != 0x20 ||
                (octets.starts(with: [0x20,0x01]) && (octets[2] < 2 || (octets[2] == 0x0d && octets[3] == 0xb8))) ||
                (octets[0] == 0x3f && (octets[1] & 0xf0) == 0xf0) { return .reserved }
            return .global
        }
        // One numeric parser for canonical and legacy IPv4. On Darwin inet_pton may
        // read leading-zero dotted fields as decimal; inet_aton normalizes them first.
        // Neither this nor the IPv6 parse resolves a name.
        if inet_aton(host, &v) == 1 { return v4(UInt32(bigEndian: v.s_addr)) }
        if host.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) { return .ambiguous }
        return .global
    }
}
