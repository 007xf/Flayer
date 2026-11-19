import Darwin
import Foundation

/// A saved WebDAV server: AList / OpenList, `rclone serve webdav`, PikPak, pCloud, Yandex.Disk, 坚果云 and
/// the like. The password is never part of this value: it lives in the Keychain under `keychainAccount`,
/// so the server can be stored in preferences.json and printed without exposing a credential.
public struct FlayerWebDAVServer: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var baseURL: URL
    /// Empty for an anonymous server.
    public var userName: String

    public init(id: UUID = UUID(), name: String, baseURL: URL, userName: String) {
        self.id = id; self.name = name; self.baseURL = baseURL; self.userName = userName
    }

    public static let keychainService = "org.flayer.webdav"
    public var keychainAccount: String { "webdav/" + id.uuidString }
    public var driveID: String { "webdav:" + id.uuidString }

    /// PikPak's 统一连接点 (the PikPak form's default). The address stays editable: PikPak lists alternates.
    public static let pikPakAddress = "https://dav.pikpak.ai/"
    public var isPikPak: Bool {
        guard let host = baseURL.host?.lowercased() else { return false }
        return host == "dav.pikpak.ai" || host == "dav.mypikpak.com"
    }

    // MARK: Address validation

    /// https, or http for loopback and private/LAN hosts only; user info, query and fragment are
    /// rejected. A bare host gets https (http for a LAN host). A trailing slash is dropped.
    public static func validatedBaseURL(_ text: String) throws -> URL {
        try validatedBaseURL(text, rootPath: "/", invalidAddressMessage: FL("请输入以 https:// 开头的服务器地址"))
    }

    static func validatedBaseURL(_ text: String, rootPath: String,
                                 invalidAddressMessage: @autoclosure () -> String) throws -> URL {
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let implied = !raw.contains("://")
        if implied { raw = "https://" + raw }
        guard var parts = URLComponents(string: raw) ?? componentsBracketingIPv6(raw),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty else {
            throw invalid(invalidAddressMessage())
        }
        guard parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else {
            throw invalid(FL("服务器地址不能包含用户名、密码或查询参数"))
        }
        let local = isLocalHost(host)
        var finalScheme = scheme
        if implied, local { finalScheme = "http" }
        guard finalScheme == "https" || local else { throw invalid(FL("公网服务器必须使用 https://，只有本机和局域网地址可以用 http://")) }
        guard parts.port.map({ (1...65535).contains($0) }) ?? true else { throw invalid(FL("端口无效")) }
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        parts.scheme = finalScheme
        parts.percentEncodedPath = path.isEmpty ? rootPath : path
        guard let url = parts.url else { throw invalid(FL("服务器地址无效")) }
        return url
    }

    /// Brackets are required in URLs. A host entered as an unbracketed IPv6 literal has no port.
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

    /// Loopback, private and link-local IP addresses, plus single-label and LAN host names.
    static func isLocalHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        let bracketed = host.hasPrefix("[") && host.hasSuffix("]")
        if bracketed { host = String(host.dropFirst().dropLast()) }
        if bracketed || host.contains(":") {
            guard let address = ipv6Address(host) else { return false }
            return withUnsafeBytes(of: address) { bytes in
                let loopback = bytes[15] == 1 && bytes.prefix(15).allSatisfy { $0 == 0 }
                let uniqueLocal = bytes[0] & 0xfe == 0xfc
                let linkLocal = bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80
                return loopback || uniqueLocal || linkLocal
            }
        }
        if [".local", ".lan", ".home.arpa", ".internal", ".localhost"].contains(where: host.hasSuffix) { return true }
        if !host.contains(".") {
            // Integer and hexadecimal IPv4 forms can also look like a single label.
            guard !host.allSatisfy(\.isNumber), !(host.hasPrefix("0x") && host.dropFirst(2).allSatisfy(\.isHexDigit)) else { return false }
            return !host.hasPrefix("-") && !host.hasSuffix("-") && host.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || $0 == "-"
            }
        }
        // Only canonical dotted-quad decimal: no leading zeros, hex, octal or short forms (010.1.1.1, 127.1).
        // Darwin's inet_pton(AF_INET, …) also accepts some dotted quads with leading zeros.
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ part in
            !part.isEmpty && part.count <= 3 && part.allSatisfy { $0 >= "0" && $0 <= "9" } && (part == "0" || !part.hasPrefix("0"))
        }) else { return false }
        let o = parts.compactMap { Int($0) }
        guard o.count == 4, o.allSatisfy({ $0 <= 255 }) else { return false }
        return o[0] == 127 || o[0] == 10 || (o[0] == 172 && (16...31).contains(o[1]))
            || (o[0] == 192 && o[1] == 168) || (o[0] == 169 && o[1] == 254)
    }

    private static func invalid(_ message: String) -> FlayerError { FlayerError(category: .unsupportedFormat, message: message) }

    // MARK: Stored list

    /// The same rules as a new server: a valid address, no duplicate address or id, a plain name and user.
    static func sanitized(_ servers: [FlayerWebDAVServer]) -> [FlayerWebDAVServer] {
        var ids = Set<UUID>(), addresses = Set<String>(), kept: [FlayerWebDAVServer] = []
        for server in servers {
            guard let url = try? validatedBaseURL(server.baseURL.absoluteString), !server.userName.contains(":"),
                  server.userName.utf8.count <= 256, server.name.utf8.count <= 256, ids.insert(server.id).inserted,
                  addresses.insert(addressKey(url)).inserted else { continue }
            var copy = server
            copy.baseURL = url
            kept.append(copy)
        }
        return kept
    }

    /// Scheme, host, port and path, case-insensitively, without a trailing slash.
    static func addressKey(_ url: URL) -> String {
        let port = url.port.map { ":\($0)" } ?? ""
        var path = url.path
        while path.hasSuffix("/") { path.removeLast() }
        return "\(url.scheme?.lowercased() ?? "")://\(url.host?.lowercased() ?? "")\(port)\(path)"
    }

    // MARK: Passwords

    /// Deletes the Keychain item of `server`; throws when it cannot.
    static func deletePassword(of server: FlayerWebDAVServer,
                               passwords: any MediaServerTokenStoring = MediaServerKeychainStore(service: keychainService)) throws {
        try passwords.setToken(nil, for: server.keychainAccount)
    }

    /// Removes a server: its Keychain item first, then the entry. When the item cannot be deleted the
    /// server stays and the error is thrown. Settings, import and reset all remove through here.
    static func remove(_ server: FlayerWebDAVServer, from servers: inout [FlayerWebDAVServer],
                       passwords: any MediaServerTokenStoring = MediaServerKeychainStore(service: keychainService)) throws {
        try deletePassword(of: server, passwords: passwords)
        servers.removeAll { $0.id == server.id }
    }

    /// Import and reset replace the list wholesale. A server that is gone, or whose address or user
    /// changed (a changed entry must not inherit the old password), loses its Keychain item first; one
    /// whose item cannot be deleted keeps its old entry. `failures` counts those.
    static func reconcile(old: [FlayerWebDAVServer], new: [FlayerWebDAVServer],
                          passwords: any MediaServerTokenStoring = MediaServerKeychainStore(service: keychainService))
        -> (servers: [FlayerWebDAVServer], failures: Int) {
        var result = new, failures = 0
        for server in old {
            let replacement = new.first { $0.id == server.id }
            if let replacement, addressKey(replacement.baseURL) == addressKey(server.baseURL), replacement.userName == server.userName { continue }
            do { try deletePassword(of: server, passwords: passwords) }
            catch {
                // The item stays, so the old entry stays with it (never an orphaned password, never an inherited one).
                failures += 1
                result.removeAll { $0.id == server.id }
                result.append(server)
            }
        }
        return (result, failures)
    }
}

extension WebDAVDriveProvider {
    /// A saved server. The password is read from `passwords` whenever a request or a media open needs it.
    public init(server: FlayerWebDAVServer,
                passwords: any MediaServerTokenStoring = MediaServerKeychainStore(service: FlayerWebDAVServer.keychainService),
                configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
                downloadDirectory: @escaping @Sendable () -> URL = { WebDAVClient.runDirectory }) {
        self.init(id: server.driveID, displayName: server.name, baseURL: { server.baseURL }, credentials: {
            guard !server.userName.isEmpty else { return nil }
            guard let password = try? passwords.token(for: server.keychainAccount), !password.isEmpty else { return nil }
            return Credentials(username: server.userName, password: password)
        }, issue: { error in
            error.category == .permissionDenied
                ? RemoteDriveIssue(message: FL("服务器拒绝了访问，请在设置里移除这个服务器后重新添加。")) : nil
        }, configuration: configuration, downloadDirectory: downloadDirectory)
    }

    /// The providers of the saved servers (the `.webDAV` group).
    public static func providers(servers: [FlayerWebDAVServer],
                                 passwords: any MediaServerTokenStoring = MediaServerKeychainStore(service: FlayerWebDAVServer.keychainService),
                                 configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
                                 downloadDirectory: @escaping @Sendable () -> URL = { WebDAVClient.runDirectory }) -> [any RemoteDriveProvider] {
        servers.map { WebDAVDriveProvider(server: $0, passwords: passwords, configuration: configuration, downloadDirectory: downloadDirectory) }
    }

    /// One PROPFIND with explicit credentials, used to verify a server before it is saved.
    public static func verify(baseURL: URL, userName: String, password: String,
                              configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral }) async throws {
        let header = userName.isEmpty ? nil : "Basic " + Data("\(userName):\(password)".utf8).base64EncodedString()
        let client = WebDAVClient(baseURL: baseURL, authorization: { _ in header }, configuration: configuration)
        do { _ = try await client.list(WebDAVClient.directoryURL(baseURL)) }
        catch let error as FlayerError where error.category == .permissionDenied {
            throw FlayerError(category: .permissionDenied, message: FL("用户名或密码不正确"), detail: error.detail)
        }
    }
}
