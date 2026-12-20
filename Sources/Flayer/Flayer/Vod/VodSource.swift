import Darwin
import Foundation

/// How an entry first entered the local list, not who can remove it or which network routes it can use.
/// The feed ID may outlive a subscription. Never store its address on the individual source.
public enum VodSourceOrigin: Codable, Equatable, Hashable, Sendable {
    case manual
    case importedConfig
    case feed(UUID)
}

/// One user-configured MacCMS v10 VOD source. Never built in; persisted in `FlayerPreferences.vodSources`.
public struct VodSource: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var baseURL: URL
    public internal(set) var origin: VodSourceOrigin = .manual
    /// Sources originating in externally supplied lists always use public-address-only transport.
    public internal(set) var publicNetworkOnly = false
    /// Exact directly callable nonstandard endpoint for an imported type-1 site, including a meaningful trailing slash.
    public internal(set) var importedEndpoint: URL?
    public var adult = false
    public var searchTimeout: TimeInterval?
    public var maximumSearchPages: Int?
    public var enabled: Bool

    public init(id: UUID = UUID(), name: String, baseURL: URL, enabled: Bool = true) {
        self.id = id
        self.name = Self.normalizedName(name, fallbackBaseURL: baseURL)
        self.baseURL = baseURL
        self.enabled = enabled
    }

    /// Validated initializer from user-entered address text.
    public init(id: UUID = UUID(), name: String = "", address: String, enabled: Bool = true) throws {
        let normalized = try Self.validatedBaseURL(address)
        self.init(id: id, name: name, baseURL: normalized, enabled: enabled)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let rawURL = try container.decode(URL.self, forKey: .baseURL)
        let validated = try Self.validatedBaseURL(rawURL.absoluteString)
        let rawName = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? ""
        let enabled = (try? container.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        self.init(id: id, name: rawName, baseURL: validated, enabled: enabled)
        let restricted = (try? container.decode(Bool.self, forKey: .publicNetworkOnly)) ?? false
        origin = (try? container.decode(VodSourceOrigin.self, forKey: .origin))
            ?? (restricted ? .importedConfig : .manual)
        // A provenance label can never revoke the public-address restriction, including on old data.
        publicNetworkOnly = restricted || origin != .manual
        if publicNetworkOnly, let exact = try? container.decode(URL.self, forKey: .importedEndpoint),
           var c = URLComponents(url: exact, resolvingAgainstBaseURL: false), c.user == nil, c.password == nil,
           c.fragment == nil, (c.queryItems ?? []).allSatisfy({ $0.name == "at" && $0.value == "json" }) {
            c.query = nil
            if let clean = c.url, let root = try? Self.validatedBaseURL(clean.absoluteString), Self.addressKey(root) == Self.addressKey(validated) {
                importedEndpoint = exact
            }
        }
        adult = (try? container.decode(Bool.self, forKey: .adult)) ?? false
        searchTimeout = (try? container.decode(Double.self, forKey: .searchTimeout)).map { min(60, max(0.25, $0)) }
        maximumSearchPages = (try? container.decode(Int.self, forKey: .maximumSearchPages)).map { min(20, max(1, $0)) }
    }

    /// The MacCMS v10 JSON API endpoint (`<baseURL>/api.php/provide/vod/`).
    var fixedAPIQuery: [URLQueryItem] {
        importedEndpoint.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
    }
    public var apiEndpointURL: URL {
        if publicNetworkOnly, let importedEndpoint { return importedEndpoint }
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        components.percentEncodedPath = path + Self.apiPath + "/"
        return components.url ?? baseURL.appendingPathComponent("api.php/provide/vod/")
    }

    /// Host (plus non-default port) shown in the source manager list.
    public var hostDisplay: String {
        Self.defaultDisplayName(for: baseURL)
    }

    /// Default source name when the user leaves the name field empty.
    public static func defaultDisplayName(for baseURL: URL) -> String {
        guard let host = baseURL.host, !host.isEmpty else { return baseURL.absoluteString }
        let displayHost = formattedHost(host)
        if let port = baseURL.port {
            let isDefault = (baseURL.scheme?.lowercased() == "https" && port == 443)
                || (baseURL.scheme?.lowercased() == "http" && port == 80)
            if !isDefault { return "\(displayHost):\(port)" }
        }
        return displayHost
    }

    /// Normalizes a source display name: collapses/strips control characters, trims whitespace,
    /// truncates safely on grapheme-cluster boundaries to <= 256 UTF-8 bytes, and falls back to the host.
    public static func normalizedName(_ raw: String, fallbackBaseURL: URL) -> String {
        var cleaned = ""
        cleaned.reserveCapacity(min(raw.count, 256))
        for scalar in raw.unicodeScalars {
            if scalar == "\n" || scalar == "\r" || scalar == "\t" {
                cleaned.append(" ")
            } else if CharacterSet.controlCharacters.contains(scalar) {
                continue
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultDisplayName(for: fallbackBaseURL) }

        var truncated = ""
        var byteCount = 0
        for ch in trimmed {
            let chBytes = String(ch).utf8.count
            if byteCount + chBytes > 256 { break }
            truncated.append(ch)
            byteCount += chBytes
        }
        let final = truncated.trimmingCharacters(in: .whitespacesAndNewlines)
        return final.isEmpty ? defaultDisplayName(for: fallbackBaseURL) : final
    }

    // MARK: Address validation

    public static let apiPath = "/api.php/provide/vod"

    /// Validates and normalizes a user-entered VOD source address:
    /// - adds `https://` when no scheme is present;
    /// - accepts `http` and `https` only;
    /// - rejects user info, fragments, control characters, and unexpected query parameters;
    /// - accepts addresses that already end with `/api.php/provide/vod` (with or without trailing slash or subpath)
    ///   and strips that suffix back to the site base URL;
    /// - strips trailing slashes and normalizes scheme and host to lowercase.
    public static func validatedBaseURL(_ text: String) throws -> URL {
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty,
              !raw.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else {
            throw invalidAddress()
        }

        if !raw.contains("://") {
            // Reject non-http(s) URI schemes without `//` (such as `javascript:…`, `file:/…`, `mailto:…`),
            // while still allowing `host:port` and bare IPv6 literals like `::1`, `::1/`, or `[::1]:8080`.
            let hostPrefixEnd = raw.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? raw.endIndex
            let hostPrefix = String(raw[..<hostPrefixEnd])
            if !raw.hasPrefix("["), ipv6Address(hostPrefix) == nil, let colon = raw.firstIndex(of: ":") {
                let beforeColon = raw[..<colon]
                let afterColon = raw[raw.index(after: colon)...]
                let hasSlashBeforeColon = beforeColon.contains("/")
                if !hasSlashBeforeColon {
                    let portPrefix = afterColon.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
                    let looksLikePort = !portPrefix.isEmpty && portPrefix.allSatisfy { $0.isASCII && $0.isNumber }
                    if !looksLikePort {
                        throw invalidAddress()
                    }
                }
            }
            raw = "https://" + raw
        }

        guard var parts = URLComponents(string: raw) ?? componentsBracketingIPv6(raw),
              let rawScheme = parts.scheme?.lowercased(),
              rawScheme == "http" || rawScheme == "https",
              let rawHost = parts.host, !rawHost.isEmpty else {
            throw invalidAddress()
        }

        guard parts.user == nil, parts.password == nil, parts.fragment == nil else {
            throw invalidAddress()
        }
        guard parts.port.map({ (1...65535).contains($0) }) ?? true else {
            throw invalidAddress()
        }
        guard isValidHost(rawHost) else {
            throw invalidAddress()
        }

        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }

        let strippedAPI: Bool
        if let range = apiSuffixRange(in: path) {
            path = String(path[..<range.lowerBound])
            while path.hasSuffix("/") { path.removeLast() }
            strippedAPI = true
        } else {
            strippedAPI = false
        }

        if parts.query != nil {
            guard strippedAPI else { throw invalidAddress() }
            parts.query = nil
        }

        parts.scheme = rawScheme
        parts.host = rawHost.lowercased()
        if (rawScheme == "https" && parts.port == 443) || (rawScheme == "http" && parts.port == 80) {
            parts.port = nil
        }
        parts.percentEncodedPath = path
        guard let url = parts.url else { throw invalidAddress() }
        return url
    }

    /// Deduplicates by id and normalized address, keeping valid entries in array order.
    public static func sanitized(_ sources: [VodSource]) -> [VodSource] {
        var seenIDs = Set<UUID>()
        var seenAddresses = Set<String>()
        var kept: [VodSource] = []
        for source in sources {
            guard let url = try? validatedBaseURL(source.baseURL.absoluteString),
                  seenIDs.insert(source.id).inserted,
                  seenAddresses.insert(addressKey(url)).inserted else {
                continue
            }
            var copy = source
            copy.baseURL = url
            copy.maximumSearchPages = copy.maximumSearchPages.map { min(20,max(1,$0)) }
            copy.searchTimeout = copy.searchTimeout.flatMap { $0.isFinite ? min(60,max(0.25,$0)) : nil }
            copy.name = normalizedName(copy.name, fallbackBaseURL: url)
            kept.append(copy)
        }
        return kept
    }

    /// Case-insensitive origin + path key without trailing slash.
    public static func addressKey(_ url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = formattedHost(url.host?.lowercased() ?? "")
        let port: String = {
            guard let p = url.port else { return "" }
            if (scheme == "https" && p == 443) || (scheme == "http" && p == 80) { return "" }
            return ":\(p)"
        }()
        var path = url.path
        while path.hasSuffix("/") { path.removeLast() }
        return "\(scheme)://\(host)\(port)\(path)"
    }

    private static func formattedHost(_ host: String) -> String {
        host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    }

    private static func apiSuffixRange(in path: String) -> Range<String.Index>? {
        guard let match = path.range(of: apiPath, options: [.backwards, .caseInsensitive]) else { return nil }
        let after = path[match.upperBound...]
        // Accept exact `/api.php/provide/vod` or `/api.php/provide/vod/at/<format>` (e.g. `/at/json`, `/at/xml`).
        if after.isEmpty {
            return match
        }
        let lowerAfter = after.lowercased()
        guard lowerAfter.hasPrefix("/at/") else { return nil }
        let formatToken = lowerAfter.dropFirst(4)
        guard (1...16).contains(formatToken.count),
              formatToken.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            return nil
        }
        return match
    }

    private static func isValidHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            return ipv6Address(String(host.dropFirst().dropLast())) != nil
        }
        if host.contains(":") {
            return ipv6Address(host) != nil
        }
        let lower = host.lowercased()
        if lower == "localhost" { return true }
        // Numeric dotted literal must be a strict IPv4 address (rejects e.g. `999.999.999.999`).
        if lower.allSatisfy({ ($0.isASCII && $0.isNumber) || $0 == "." }) {
            return ipv4Address(lower) != nil
        }
        let labels = lower.split(separator: ".", omittingEmptySubsequences: false)
        // Require at least two DNS labels so accidental search words/garbage are rejected.
        guard labels.count >= 2, labels.allSatisfy({ label in
            (1...63).contains(label.count)
                && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }) else {
            return false
        }
        // TLD cannot be purely numeric.
        guard let tld = labels.last, tld.contains(where: { $0.isASCII && $0.isLetter }) else {
            return false
        }
        return true
    }

    private static func ipv4Address(_ host: String) -> in_addr? {
        var address = in_addr()
        guard !host.utf8.contains(0), inet_pton(AF_INET, host, &address) == 1 else { return nil }
        return address
    }

    private static func componentsBracketingIPv6(_ raw: String) -> URLComponents? {
        guard let schemeEnd = raw.range(of: "://")?.upperBound else { return nil }
        let rest = raw[schemeEnd...]
        let hostEnd = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? rest.endIndex
        let host = rest[..<hostEnd]
        guard !host.contains(where: { "[]@\\".contains($0) }), ipv6Address(String(host)) != nil else { return nil }
        return URLComponents(string: "\(raw[..<schemeEnd])[\(host)]\(rest[hostEnd...])")
    }

    private static func ipv6Address(_ host: String) -> in6_addr? {
        let literal = String(host.prefix { $0 != "%" })
        var address = in6_addr()
        guard !host.utf8.contains(0), !host.hasSuffix("%"), inet_pton(AF_INET6, literal, &address) == 1 else { return nil }
        return address
    }

    private static func invalidAddress() -> FlayerError {
        FlayerError(category: .unsupportedFormat, message: FL("这不是一个网址。示例：https://example.invalid"))
    }
}
